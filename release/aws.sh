#!/usr/bin/env bash
# Publishes a built firmware to AWS IoT Jobs (SEIII-740).
#
#   1. upload the signed image to the stack's firmware bucket, under firmware/<version>/
#   2. create a job for the cohort's thing group, whose document carries a
#      presigned-URL placeholder; AWS IoT turns it into a short-lived HTTPS
#      link when a device asks for the document
#   3. roll the job out in stages, and cancel it on its own if too many
#      devices fail (abort config)
#
# The stack in infra/aws must be deployed first (cd infra/aws && npm run deploy).
# Credentials come from the AWS profile in use (AWS_PROFILE); none are stored here.
#
# COHORT is a thing group: "default" is every trial device (<trial>-devices);
# any other name is the thing group <trial>-<cohort>, created beforehand.
# ROLLOUT is not a percentage on AWS: Jobs targets whole groups, so a partial
# rollout is a smaller cohort. ROLLOUT below 100 instead starts the job slowly
# (exponential rate), which is AWS's form of a staged rollout.
#
# Called by: make release PLATFORM=aws VERSION=<v> [COHORT=default] [ROLLOUT=100]
# Usage (inside the container): bash release/aws.sh <build dir | image.bin> <version> [cohort] [rollout %]
# DRY_RUN=1 prints the AWS commands instead of running them.
set -euo pipefail

BUILD="${1:?usage: aws.sh <build dir | image.bin> <version> [cohort] [rollout %]}"
VERSION="${2:?version missing}"
COHORT="${3:-default}"
ROLLOUT="${4:-100}"
STACK="${OTA_AWS_STACK:-OtaTrialStack}"
TRIAL="${OTA_AWS_TRIAL:-ota-trial}"
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-ap-south-1}}"

fail() { echo "FAIL: $*" >&2; exit 1; }
run() { if [[ "${DRY_RUN:-0}" == 1 ]]; then printf 'would run:'; printf ' %q' "$@"; echo; else "$@"; fi; }

if [[ -f "$BUILD" ]]; then IMAGE="$BUILD"; else IMAGE="$BUILD/esp32-ota.bin"; fi
[[ -f "$IMAGE" ]] || fail "no firmware in $BUILD"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]] || fail "version must be dotted numbers, got '$VERSION'"
[[ "$COHORT" =~ ^[a-zA-Z0-9_-]+$ ]] || fail "cohort must be letters, digits, - or _"
[[ "$ROLLOUT" =~ ^[0-9]+$ ]] && (( ROLLOUT >= 1 && ROLLOUT <= 100 )) || fail "rollout must be 1-100, got '$ROLLOUT'"

# The version inside the image is what the device compares against.
BUILT_VERSION="$(python3 "$(dirname "$0")/../factory/factory_tools.py" image-version "$IMAGE")"
[[ "$BUILT_VERSION" == "$VERSION" ]] || fail "$IMAGE is version $BUILT_VERSION, not $VERSION"

output() { # <stack output key>
    if [[ "${DRY_RUN:-0}" == 1 ]]; then echo "<$1>"; return; fi
    aws cloudformation describe-stacks --region "$REGION" --stack-name "$STACK" \
        --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
}
BUCKET="$(output FirmwareBucketName)"
ROLE_ARN="$(output PresignedUrlRoleArn)"
if [[ "$COHORT" == default ]]; then GROUP="$TRIAL-devices"; else GROUP="$TRIAL-$COHORT"; fi
if [[ "${DRY_RUN:-0}" == 1 ]]; then
    GROUP_ARN="<arn of thing group $GROUP>"
else
    GROUP_ARN="$(aws iot describe-thing-group --region "$REGION" --thing-group-name "$GROUP" --query thingGroupArn --output text)" \
        || fail "no thing group $GROUP; create it or use COHORT=default"
fi

KEY="firmware/$VERSION/esp32-ota.bin"
SIZE="$(stat -c %s "$IMAGE")"
SHA256="$(sha256sum "$IMAGE" | cut -d' ' -f1)"
JOB_ID="esp32-ota-${VERSION//./-}-$(date +%Y%m%d%H%M%S)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "== 1. Upload $IMAGE ($SIZE bytes) to s3://$BUCKET/$KEY"
run aws s3 cp --region "$REGION" "$IMAGE" "s3://$BUCKET/$KEY" --only-show-errors

echo "== 2. Create job $JOB_ID for thing group $GROUP"
# The device reads version and url; size and sha256 let it check the download
# before ota_core verifies the image and its signature.
cat > "$WORK/document.json" <<EOF
{"operation": "ota", "version": "$VERSION", "size": $SIZE, "sha256": "$SHA256",
 "url": "\${aws:iot:s3-presigned-url-v2:https://s3.$REGION.amazonaws.com/$BUCKET/$KEY}"}
EOF
if (( ROLLOUT < 100 )); then
    # Start with ROLLOUT devices a minute, doubling each time 5 succeed.
    ROLLOUT_CONFIG="{\"exponentialRate\": {\"baseRatePerMinute\": $ROLLOUT, \"incrementFactor\": 2, \"rateIncreaseCriteria\": {\"numberOfSucceededThings\": 5}}, \"maximumPerMinute\": 100}"
else
    ROLLOUT_CONFIG='{"maximumPerMinute": 100}'
fi
run aws iot create-job --region "$REGION" \
    --job-id "$JOB_ID" \
    --targets "$GROUP_ARN" \
    --target-selection CONTINUOUS \
    --document "file://$WORK/document.json" \
    --description "esp32-ota $VERSION to $GROUP" \
    --presigned-url-config "roleArn=$ROLE_ARN,expiresInSec=3600" \
    --job-executions-rollout-config "$ROLLOUT_CONFIG" \
    --abort-config '{"criteriaList": [{"failureType": "ALL", "action": "CANCEL", "thresholdPercentage": 20, "minNumberOfExecutedThings": 5}]}' \
    --timeout-config '{"inProgressTimeoutInMinutes": 30}'

echo "PASS: $VERSION published to AWS IoT Jobs as $JOB_ID (thing group $GROUP)"
echo "Stop it with: aws iot cancel-job --region $REGION --job-id $JOB_ID"

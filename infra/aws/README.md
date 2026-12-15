# AWS infrastructure for the OTA trial

The AWS resources the AWS IoT trial needs (SEIII-740), as code (SEIII-746), in one CDK stack written in TypeScript. Nothing here holds a secret: device certificates are made at the factory, and AWS credentials come from your AWS profile.

| Resource | What it is for |
| --- | --- |
| Firmware bucket | Signed images under `firmware/<version>/`. Private, encrypted, versioned, TLS only. Old object versions expire after 30 days |
| Thing group `ota-trial-devices` | Every trial device joins it at the factory; a release job targets it |
| IoT policy `ota-trial-device` | A device may connect only as the thing its certificate is attached to, and use only its own Jobs and Device Shadow topics |
| IAM role `ota-trial-presigned-url` | AWS IoT assumes it to turn the bucket URL in a job document into a short-lived download link. Only IoT jobs in this account can assume it, and it can read only `firmware/*` |

A release is not part of the stack: `release/aws.sh` uploads the image and creates the job (see below).

## Check it without an AWS account

```bash
cd infra/aws
npm ci
npm test                                       # 6 checks on the template
CDK_DEFAULT_ACCOUNT=111111111111 npx cdk synth --quiet   # writes cdk.out/OtaTrialStack.template.json
```

The tests check that the bucket is private and refuses plain HTTP, that the device policy is scoped to the device's own thing, and that the presigned-URL role is limited to IoT jobs and `firmware/*`. CI runs them on every push.

## Deploy it

Needs an AWS profile for the trial account (ap-south-1). Use a dedicated IAM user or role for the trial, not your root credentials.

```bash
cd infra/aws
export AWS_PROFILE=ota-trial
npx cdk bootstrap aws://<account id>/ap-south-1   # once per account and region
npm run deploy
```

To remove everything, including the uploaded images: `npx cdk destroy`.

## Publish a release

`release/aws.sh` does it, from the repository root with the same profile. Once the AWS firmware adapter exists (`PLATFORM=aws`, the next step of SEIII-740), `make release PLATFORM=aws VERSION=1.0.1 AWS_PROFILE=ota-trial` builds the image and calls it. Until then, it can be tried against any release image without touching AWS:

```bash
DRY_RUN=1 bash release/aws.sh build/qemu-local-release-1.0.1 1.0.1 default 10   # print the AWS commands only
```

The job document carries `${aws:iot:s3-presigned-url-v2:...}`, which AWS IoT replaces with a one-hour download link when a device asks for the job. The job targets the thing group continuously (devices added later get it too), starts slowly when `ROLLOUT` is below 100, and cancels itself if 20% of at least 5 devices fail.

## Sources

Checked on 15 December 2026.

- [AWS IoT: Managing jobs](https://docs.aws.amazon.com/iot/latest/developerguide/create-manage-jobs.html): the presigned-URL placeholder, and the role's trust policy with `aws:SourceAccount` and `aws:SourceArn`.
- [AWS IoT API: PresignedUrlConfig](https://docs.aws.amazon.com/iot/latest/apireference/API_PresignedUrlConfig.html): `expiresInSec` from 60 to 3600 seconds.
- [AWS IoT API: CreateJob](https://docs.aws.amazon.com/iot/latest/apireference/API_CreateJob.html): targets, `targetSelection`, rollout and abort settings.
- [AWS IoT API: AbortCriteria](https://docs.aws.amazon.com/iot/latest/apireference/API_AbortCriteria.html): failure types and threshold.
- [AWS IoT Device Shadow service](https://docs.aws.amazon.com/iot/latest/developerguide/iot-thing-shadows.html): the shadow topics the device policy allows.

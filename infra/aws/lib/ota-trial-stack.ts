/**
 * AWS side of the OTA trial (SEIII-740, SEIII-746).
 *
 * Everything a release and a device need, and nothing that holds a secret:
 *   - firmware bucket: signed images, private, versioned, TLS only
 *   - thing group: every trial device joins it at the factory; jobs target it
 *   - device policy: a device may connect only as its own thing and use only
 *     its own Jobs and Device Shadow topics
 *   - presigned-URL role: AWS IoT assumes it to turn the bucket URL in a job
 *     document into a short-lived download link for the device
 *
 * Device certificates are not created here: the factory creates one per
 * device (approach A in decision record 003) and attaches this policy.
 * Releases (upload + job) are made by release/aws.sh, not by this stack.
 */
import { CfnOutput, Duration, RemovalPolicy, Stack, StackProps } from 'aws-cdk-lib';
import * as iam from 'aws-cdk-lib/aws-iam';
import * as iot from 'aws-cdk-lib/aws-iot';
import * as s3 from 'aws-cdk-lib/aws-s3';
import { Construct } from 'constructs';

export interface OtaTrialStackProps extends StackProps {
  /** Prefix for named resources, e.g. "ota-trial". */
  readonly trialName: string;
}

export class OtaTrialStack extends Stack {
  constructor(scope: Construct, id: string, props: OtaTrialStackProps) {
    super(scope, id, props);
    const name = props.trialName;

    const bucket = new s3.Bucket(this, 'FirmwareBucket', {
      blockPublicAccess: s3.BlockPublicAccess.BLOCK_ALL,
      encryption: s3.BucketEncryption.S3_MANAGED,
      enforceSSL: true,
      versioned: true,
      // Old versions of an image are kept for a while so a job that is still
      // running can finish, then removed.
      lifecycleRules: [{ noncurrentVersionExpiration: Duration.days(30) }],
      // A trial: deleting the stack deletes the images too.
      removalPolicy: RemovalPolicy.DESTROY,
      autoDeleteObjects: true,
    });

    const group = new iot.CfnThingGroup(this, 'DeviceGroup', {
      thingGroupName: `${name}-devices`,
      thingGroupProperties: { thingGroupDescription: 'ESP32 OTA trial devices (SEIII-740)' },
    });

    const thingArn = `arn:${this.partition}:iot:${this.region}:${this.account}`;
    const policy = new iot.CfnPolicy(this, 'DevicePolicy', {
      policyName: `${name}-device`,
      policyDocument: {
        Version: '2012-10-17',
        Statement: [
          {
            // Connect only with the client ID of the thing the certificate is attached to.
            Effect: 'Allow',
            Action: 'iot:Connect',
            Resource: `${thingArn}:client/\${iot:Connection.Thing.ThingName}`,
            Condition: { Bool: { 'iot:Connection.Thing.IsAttached': 'true' } },
          },
          {
            Effect: 'Allow',
            Action: ['iot:Publish', 'iot:Receive'],
            Resource: [
              `${thingArn}:topic/$aws/things/\${iot:Connection.Thing.ThingName}/jobs/*`,
              `${thingArn}:topic/$aws/things/\${iot:Connection.Thing.ThingName}/shadow/*`,
            ],
          },
          {
            Effect: 'Allow',
            Action: 'iot:Subscribe',
            Resource: [
              `${thingArn}:topicfilter/$aws/things/\${iot:Connection.Thing.ThingName}/jobs/*`,
              `${thingArn}:topicfilter/$aws/things/\${iot:Connection.Thing.ThingName}/shadow/*`,
            ],
          },
        ],
      },
    });

    // AWS IoT assumes this role to presign the firmware URL in each job document.
    const presignRole = new iam.Role(this, 'PresignedUrlRole', {
      roleName: `${name}-presigned-url`,
      description: 'Lets AWS IoT Jobs create presigned S3 URLs for firmware downloads',
      assumedBy: new iam.ServicePrincipal('iot.amazonaws.com', {
        conditions: {
          StringEquals: { 'aws:SourceAccount': this.account },
          ArnLike: { 'aws:SourceArn': `${thingArn}:job/*` },
        },
      }),
    });
    bucket.grantRead(presignRole, 'firmware/*');

    new CfnOutput(this, 'FirmwareBucketName', { value: bucket.bucketName });
    new CfnOutput(this, 'ThingGroupName', { value: group.ref });
    new CfnOutput(this, 'ThingGroupArn', { value: group.attrArn });
    new CfnOutput(this, 'DevicePolicyName', { value: policy.ref });
    new CfnOutput(this, 'PresignedUrlRoleArn', { value: presignRole.roleArn });
  }
}

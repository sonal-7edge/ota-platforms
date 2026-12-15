// Checks the stack offline (no AWS account): run with npm test.
import { test } from 'node:test';
import { App } from 'aws-cdk-lib';
import { Match, Template } from 'aws-cdk-lib/assertions';
import { OtaTrialStack } from '../lib/ota-trial-stack';

const template = Template.fromStack(
  new OtaTrialStack(new App(), 'Test', { trialName: 'ota-trial', env: { account: '111111111111', region: 'ap-south-1' } }),
);

test('firmware bucket is private, encrypted and versioned', () => {
  template.hasResourceProperties('AWS::S3::Bucket', {
    PublicAccessBlockConfiguration: {
      BlockPublicAcls: true, BlockPublicPolicy: true, IgnorePublicAcls: true, RestrictPublicBuckets: true,
    },
    VersioningConfiguration: { Status: 'Enabled' },
    BucketEncryption: Match.anyValue(),
  });
});

test('bucket refuses plain HTTP', () => {
  template.hasResourceProperties('AWS::S3::BucketPolicy', {
    PolicyDocument: {
      Statement: Match.arrayWith([
        Match.objectLike({ Effect: 'Deny', Condition: { Bool: { 'aws:SecureTransport': 'false' } } }),
      ]),
    },
  });
});

test('device policy limits each device to its own thing and topics', () => {
  const policies = template.findResources('AWS::IoT::Policy');
  const doc = JSON.stringify(Object.values(policies)[0]);
  if (!doc.includes('${iot:Connection.Thing.ThingName}')) throw new Error('policy is not scoped to the thing');
  if (doc.includes('"Resource":"*"')) throw new Error('policy has a wildcard resource');
  if (!doc.includes('iot:Connection.Thing.IsAttached')) throw new Error('connect does not require an attached certificate');
});

test('presigned-URL role is assumable only by AWS IoT jobs in this account', () => {
  template.hasResourceProperties('AWS::IAM::Role', {
    AssumeRolePolicyDocument: {
      Statement: [
        Match.objectLike({
          Principal: { Service: 'iot.amazonaws.com' },
          Condition: {
            StringEquals: { 'aws:SourceAccount': '111111111111' },
            ArnLike: { 'aws:SourceArn': Match.anyValue() },
          },
        }),
      ],
    },
  });
});

test('presigned-URL role is limited to IoT jobs and reads only firmware/', () => {
  const roles = JSON.stringify(template.findResources('AWS::IAM::Role'));
  if (!roles.includes(':job/*')) throw new Error('trust policy is not limited to IoT jobs');
  const policies = JSON.stringify(template.findResources('AWS::IAM::Policy'));
  if (!policies.includes('/firmware/*')) throw new Error('role can read more than firmware/');
});

test('thing group exists for job targeting', () => {
  template.hasResourceProperties('AWS::IoT::ThingGroup', { ThingGroupName: 'ota-trial-devices' });
});

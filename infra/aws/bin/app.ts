#!/usr/bin/env node
// Region and account come from the AWS profile in use (AWS_PROFILE); the
// trial runs in ap-south-1. Nothing here holds credentials.
import { App } from 'aws-cdk-lib';
import { OtaTrialStack } from '../lib/ota-trial-stack';

const app = new App();
const trialName = app.node.tryGetContext('trialName') ?? 'ota-trial';

new OtaTrialStack(app, 'OtaTrialStack', {
  trialName,
  env: { account: process.env.CDK_DEFAULT_ACCOUNT, region: process.env.CDK_DEFAULT_REGION ?? 'ap-south-1' },
  description: 'ESP32 OTA trial on AWS IoT Jobs (SEIII-740, SEIII-746)',
  tags: { project: 'ota-platforms', okr: 'SEIII-716' },
});

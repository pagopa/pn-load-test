#! /bin/sh -e

echo "=== k6 pre-launch Script Started. USE_AWS_AGENT=$USE_AWS_AGENT "

if ( [ "$USE_AWS_AGENT" = "true" ] ) then
  echo "Start AWS profile configuration"

  mkdir -p "$HOME/.aws"

  cat << EOF > "$HOME/.aws/credentials"
[AmazonCloudWatchAgent]
aws_access_key_id = $AWS_ACCESS_KEY_ID
aws_secret_access_key = $AWS_SECRET_ACCESS_KEY
aws_session_token = $AWS_SESSION_TOKEN
region = $AWS_REGION
EOF

  echo "Start cloudwatch agent."
  # The container already runs as the non-root user: start-amazon-cloudwatch-agent would try to
  # switch user (allowed only to root), so translate the config and start the agent binary directly.
  CW_AGENT=/opt/aws/amazon-cloudwatch-agent
  $CW_AGENT/bin/config-translator -multi-config remove \
    -input $CW_AGENT/etc/amazon-cloudwatch-agent.json \
    -input-dir $CW_AGENT/etc/amazon-cloudwatch-agent.d \
    -output $CW_AGENT/etc/amazon-cloudwatch-agent.toml \
    -mode auto -config $CW_AGENT/etc/common-config.toml
  $CW_AGENT/bin/amazon-cloudwatch-agent \
    -config $CW_AGENT/etc/amazon-cloudwatch-agent.toml \
    -envconfig $CW_AGENT/etc/env-config.json \
    -otelconfig $CW_AGENT/etc/amazon-cloudwatch-agent.yaml \
    -pidfile $CW_AGENT/var/amazon-cloudwatch-agent.pid &
  sleep 10
  export K6_STATSD_ENABLE_TAGS=true
fi

echo ""
echo ""
echo "===                            LAUNCH K6                            ==="
echo "======================================================================="
echo k6 $*
k6 $*

aws_cloudwatch_agent_log_file="/opt/aws/amazon-cloudwatch-agent/logs/amazon-cloudwatch-agent.log"
if ( [ -e $aws_cloudwatch_agent_log_file ] ) then
  echo "============ CloudWatch agent logs"
  echo "=============================================================="
  sleep 60
  cat $aws_cloudwatch_agent_log_file
fi


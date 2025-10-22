Encoding.default_external = Encoding::UTF_8
Encoding.default_internal = Encoding::UTF_8
require 'json'
# require 'aws-sdk-bedrockruntime'
require 'aws-sdk-bedrock' 
require 'aws-sdk-s3'
require 'aws-sdk-secretsmanager'
require 'time'

def lambda_handler(event:, context:)
  health_status = "operational"
  checks = {}
  
  # 1. Check Bedrock API
  bedrock_check = check_bedrock
  checks[:bedrock_api] = bedrock_check
  health_status = "degraded" if bedrock_check[:status] != "healthy"
  
  # 2. Check S3 Storage
  s3_check = check_s3
  checks[:s3_storage] = s3_check
  health_status = "degraded" if s3_check[:status] != "healthy"
  
  # 3. Runtime check (always healthy if we got here)
  checks[:lambda_runtime] = { status: "healthy", latency_ms: 0 }
  
  # Build response
  response = {
    platform_status: health_status,
    timestamp_utc: Time.now.utc.iso8601,
    dependency_checks: checks,
    platform_version: "2.3.1"
  }
  
  status_code = health_status == "operational" ? 200 : 503
  
  {
    statusCode: status_code,
    headers: {
      'Content-Type' => 'application/json',
      'Access-Control-Allow-Origin' => '*'
    },
    body: response.to_json
  }
rescue => e
  {
    statusCode: 500,
    headers: { 'Content-Type' => 'application/json' },
    body: {
      platform_status: "unhealthy",
      timestamp_utc: Time.now.utc.iso8601,
      error: e.message
    }.to_json
  }
end

def check_bedrock
  start_time = Time.now
  
  begin
    client = Aws::Bedrock::Client.new(region: 'us-east-1')
    
    # Lightweight check - list models
    response = client.list_foundation_models({})
    
    latency = ((Time.now - start_time) * 1000).round
    
    {
      status: "healthy",
      latency_ms: latency,
      message: "Bedrock API accessible"
    }
  rescue => e
    latency = ((Time.now - start_time) * 1000).round
    
    {
      status: "unhealthy",
      latency_ms: latency,
      error: e.message
    }
  end
end

def check_s3
  start_time = Time.now
  
  begin
    s3 = Aws::S3::Client.new(region: 'us-east-1')
    
    # Try to list objects in bucket (lightweight operation)
    response = s3.list_objects_v2({
      bucket: 'umm-digital-template',
      max_keys: 1
    })
    
    latency = ((Time.now - start_time) * 1000).round
    
    {
      status: "healthy",
      latency_ms: latency,
      message: "S3 bucket accessible"
    }
  rescue => e
    latency = ((Time.now - start_time) * 1000).round
    
    {
      status: "unhealthy",
      latency_ms: latency,
      error: e.message
    }
  end
end
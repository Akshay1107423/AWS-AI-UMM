require 'json'
require 'aws-sdk-s3'
require 'aws-sdk-bedrockruntime'
require 'aws-sdk-secretsmanager'

# Initialize Secrets Manager client
$secrets_manager = Aws::SecretsManager::Client.new(region: "us-east-1")

# Cache secrets to avoid repeated API calls
$secrets_cache = {}

def get_secret(secret_name)
  return $secrets_cache[secret_name] if $secrets_cache.key?(secret_name)
  
  begin
    response = $secrets_manager.get_secret_value(secret_id: secret_name)
    secret_data = JSON.parse(response.secret_string)
    $secrets_cache[secret_name] = secret_data
    return secret_data
  rescue => e
    puts "Error retrieving secret #{secret_name}: #{e.message}"
    raise
  end
end

# Retrieve configurations from Secrets Manager
def initialize_clients
  environment = ENV['ENVIRONMENT'] || 'production'
  
  s3_config = get_secret("umm/platform/s3-config-#{environment}")
  bedrock_config = get_secret("umm/platform/bedrock-config-#{environment}")
  
  {
    s3_bucket: s3_config['bucket_name'],
    s3_region: s3_config['region'],
    bedrock_region: bedrock_config['region'],
    claude_model: bedrock_config['model_id_claude'],
    titan_model: bedrock_config['model_id_titan']
  }
end

# Initialize AWS clients (will be done once per Lambda container)
config = initialize_clients
$bedrock = Aws::BedrockRuntime::Client.new(region: config[:bedrock_region])
$s3 = Aws::S3::Client.new(region: config[:s3_region])
$presigner = Aws::S3::Presigner.new(client: $s3)
$s3_bucket = config[:s3_bucket]
$claude_model = config[:claude_model]
$titan_model = config[:titan_model]

def create_image_prompt(classification)
  industry = classification['industry'] || 'business'
  topic = classification['topic'] || 'general'
  tone = classification['tone'] || 'professional'
  content_type = classification['content_type']
  
  industry_contexts = {
    'technology' => {
      pain_points: 'complexity, inefficiency, outdated systems',
      aspirations: 'automation, innovation, digital transformation',
      visuals: 'sleek interfaces, data flows, connected systems, futuristic elements'
    },
    'healthcare' => {
      pain_points: 'patient care challenges, regulatory compliance, costs',
      aspirations: 'better outcomes, efficiency, patient satisfaction',
      visuals: 'caring professionals, modern facilities, health technology, patient-focused'
    },
    'finance' => {
      pain_points: 'market volatility, compliance, risk management',
      aspirations: 'growth, security, smart investments, financial freedom',
      visuals: 'upward trends, security symbols, professional advisors, success imagery'
    },
    'education' => {
      pain_points: 'engagement, outdated methods, resource constraints',
      aspirations: 'student success, innovative learning, skill development',
      visuals: 'interactive learning, engaged students, modern classrooms, achievement'
    }
  }
  
  marketing_tones = {
    'professional' => 'authoritative, trustworthy, expert positioning',
    'approachable' => 'friendly, accessible, relatable, human-centered',
    'innovative' => 'cutting-edge, forward-thinking, disruptive, pioneering',
    'urgent' => 'action-oriented, time-sensitive, compelling, decisive',
    'educational' => 'informative, clear, step-by-step, enlightening',
    'aspirational' => 'inspiring, goal-oriented, success-focused, transformative'
  }
  
  context = industry_contexts[industry.downcase] || {
    pain_points: 'business challenges, inefficiencies',
    aspirations: 'growth, success, improvement',
    visuals: 'professional setting, business success'
  }
  
  tone_style = marketing_tones[tone.downcase] || 'professional, polished'
  
  case content_type
  when "social_media"
    prompt = build_social_prompt(topic, context, tone_style)
  when "blog"
    prompt = build_blog_prompt(topic, context, tone_style)
  when "whitepaper"
    prompt = build_whitepaper_prompt(topic, context, tone_style)
  end
  
  truncate_prompt(prompt)
end

def build_social_prompt(topic, context, tone_style)
  "Do NOT include any text, words, letters, numbers, symbols, or watermarks in the image; text in the image is strictly prohibited. Social media visual: #{topic} solution showcase. Scene: #{context[:visuals]} highlighting #{context[:aspirations]}. #{tone_style} style. Eye-catching composition, social media optimized, engaging visual hierarchy, scroll-stopping appeal, shareable quality. No text, please."
end

def build_blog_prompt(topic, context, tone_style)
  "Do NOT include any text, words, letters, numbers, symbols, or watermarks in the image; text in the image is strictly prohibited. Blog header: #{topic} expertise demonstration. Visual: #{context[:visuals]} with problem-solution narrative. #{tone_style} approach. Editorial quality, curiosity-driving, wide format, professional photography style, topic relevance clear. No text, please."
end

def build_whitepaper_prompt(topic, context, tone_style)
  "Do NOT include any text, words, letters, numbers, symbols, or watermarks in the image; text in the image is strictly prohibited. Whitepaper cover: #{topic} thought leadership. Abstract: #{context[:visuals]} with data visualization elements. #{tone_style} presentation. Corporate credibility, infographic elements, research-backed appearance, industry authority, clean minimal design. No text, please."
end

def truncate_prompt(prompt)
  prompt.length > 512 ? "#{prompt[0, 509]}..." : prompt
end

def generate_image(classification, bedrock)
  image_prompt = create_image_prompt(classification)
  
  body = {
    taskType: "TEXT_IMAGE",
    textToImageParams: {
      text: image_prompt,
      negativeText: "text, letters, words, captions, subtitles, unreadable items, watermark, signature, characters, numbers, blurry text, distorted letters, unreadable words, pixelated text, blurry, low quality"
    },
    imageGenerationConfig: {
      quality: "premium",
      numberOfImages: 1,
      height: 1024,
      width: 1024,
      cfgScale: 8.0,
      seed: 0
    }
  }.to_json

  response = bedrock.invoke_model({
    model_id: $titan_model,
    content_type: "application/json",
    accept: "application/json",
    body: body
  })

  result = JSON.parse(response.body.read)
  result["images"][0]
end

def model_body(prompt, max_tokens)
  {
    model_id: $claude_model,
    content_type: "application/json",
    accept: "application/json",
    body: {
      anthropic_version: "bedrock-2023-05-31",
      max_tokens: max_tokens,
      messages: [{
        role: "user",
        content: prompt
      }],
      temperature: 0.7
    }.to_json
  }
end

def classify_brief(brief, bedrock)
  brief = brief.force_encoding('UTF-8').encode('UTF-8', invalid: :replace, undef: :replace)
  
  prompt = <<~PROMPT
    Extract the following from this customer brief:
    - content_type (should only be any of these three: "social_media", "blog", or "whitepaper")
    - topic
    - industry
    - tone
    - platform (only if content_type is "social_media")

    Brief: "#{brief}"

    Return ONLY a valid JSON object with no markdown formatting or code blocks.
  PROMPT

  response = bedrock.invoke_model(model_body(prompt, 300))
  response_content = response.body.read
  parsed = JSON.parse(response_content)
  classification_text = parsed["content"][0]["text"]
  JSON.parse(classification_text)
end

def lambda_handler(event:, context:)
  Encoding.default_external = Encoding::UTF_8
  Encoding.default_internal = Encoding::UTF_8

  body = event["body"] ? JSON.parse(event["body"]) : event
  brief = body["brief"]

  classification = classify_brief(brief, $bedrock)

  content_thread = Thread.new do
    begin
      company_file = $s3.get_object(bucket: $s3_bucket, key: "brand_profile.json")
      company_data = JSON.parse(company_file.body.read)
      brand_positioning = company_data["brand_kit"]
      messaging_framework = company_data["messaging_framework"]

      template_key = "#{classification["content_type"]}.json"
      s3_template = $s3.get_object(bucket: $s3_bucket, key: template_key)
      template = JSON.parse(s3_template.body.read)

      prompt = template["prompt"]
        .gsub('{industry}', classification["industry"] || "general")
        .gsub('{topic}', classification["topic"])
        .gsub('{tone}', classification["tone"] || "normal")
        .gsub('{brand_positioning}', brand_positioning.to_json)
        .gsub('{messaging_framework}', messaging_framework.to_json)

      if classification["content_type"] == "social_media"
        platform = classification["platform"] || "LinkedIn"
        prompt.gsub!('{platform}', platform)
      end

      max_tokens = case classification["content_type"]
        when "social_media" then 500
        when "blog" then 1500
        when "whitepaper" then 1500
      end

      cta_instruction = case classification["content_type"]
      when "social_media"
        "\n\nInclude a catchy CTA suited for #{classification["platform"] || "LinkedIn"} at the end."
      when "blog"
        "\n\nEnd with a persuasive CTA encouraging readers to learn more or contact us."
      when "whitepaper"
        "\n\nConclude with a strong CTA inviting readers to download or request a demo."
      else
        "\n\nInclude a relevant CTA appropriate for the content."
      end
      
      prompt += cta_instruction

      response = $bedrock.invoke_model(model_body(prompt, max_tokens))
      response_content = response.body.read
      parsed = JSON.parse(response_content)
      generated_content = parsed["content"][0]['text']
    rescue => e
      puts "Content generation failed: #{e.message}"
      nil
    end
  end

  image_thread = Thread.new do
    begin
      image_data = generate_image(classification, $bedrock)
      
      image_key = "content_images/#{Time.now.to_i}-#{classification['content_type']}.jpg"
      
      $s3.put_object(
        bucket: $s3_bucket,
        key: image_key,
        body: Base64.decode64(image_data),
        content_type: "image/jpeg"
      )
      
      temp_url = $presigner.presigned_url(
        :get_object,
        bucket: $s3_bucket,
        key: image_key,
        expires_in: 3600
      )
      
      # Use CloudFront if available, otherwise S3 direct
      cloudfront_domain = ENV['CLOUDFRONT_DOMAIN']
      if cloudfront_domain
        image_url = "https://#{cloudfront_domain}/#{image_key}"
      else
        image_url = "https://#{$s3_bucket}.s3.amazonaws.com/#{image_key}"
      end
      
      { temp_url: temp_url, s3_url: image_url }
    rescue => e
      puts "Image generation failed: #{e.message}"
      nil
    end
  end

  generated_content = content_thread.value
  image_result = image_thread.value

  {
    statusCode: 200,
    headers: {
      'Content-Type' => 'application/json',
      'Access-Control-Allow-Origin' => '*',
      'Access-Control-Allow-Methods' => 'POST, OPTIONS',
      'Access-Control-Allow-Headers' => 'Content-Type, Authorization'
    },
    body: {
      classified_brief: classification,
      generated_content: generated_content,
      generated_image: image_result
    }.to_json
  }
end

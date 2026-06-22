require "json"
require "uri"

module Hotdish
  module S3
    module Providers
      record Region, code : String, label : String

      record Provider,
        id : String,
        label : String,
        kind : String,
        keys : String,
        endpoint : String = "",
        region : String? = nil,
        path_style : Bool = false,
        note : String? = nil,
        value_label : String? = nil,
        value_help : String? = nil,
        placeholder : String? = nil,
        regions : Array(Region) = [] of Region,
        host : String? = nil,
        region_from_host : Bool = false do
        def host_regex : Regex?
          host.try { |source| Regex.new(source) }
        end

        def to_json(json : JSON::Builder) : Nil
          json.object do
            json.field "id", id
            json.field "label", label
            json.field "kind", kind
            json.field "keys", keys
            json.field "endpoint", endpoint
            json.field "region", region
            json.field "path_style", path_style
            json.field "note", note
            json.field "value_label", value_label
            json.field "value_help", value_help
            json.field "placeholder", placeholder
            json.field "host", host
            json.field "region_from_host", region_from_host
            json.field "regions" do
              json.array do
                regions.each do |item|
                  json.object do
                    json.field "code", item.code
                    json.field "label", item.label
                  end
                end
              end
            end
          end
        end
      end

      record Detected, id : String, value : String

      DEFAULT_REGION = "us-east-1"

      AWS_REGIONS = [
        Region.new("us-east-1", "US East (N. Virginia)"),
        Region.new("us-east-2", "US East (Ohio)"),
        Region.new("us-west-1", "US West (N. California)"),
        Region.new("us-west-2", "US West (Oregon)"),
        Region.new("af-south-1", "Africa (Cape Town)"),
        Region.new("ap-east-1", "Asia Pacific (Hong Kong)"),
        Region.new("ap-east-2", "Asia Pacific (Taipei)"),
        Region.new("ap-south-1", "Asia Pacific (Mumbai)"),
        Region.new("ap-south-2", "Asia Pacific (Hyderabad)"),
        Region.new("ap-southeast-1", "Asia Pacific (Singapore)"),
        Region.new("ap-southeast-2", "Asia Pacific (Sydney)"),
        Region.new("ap-southeast-3", "Asia Pacific (Jakarta)"),
        Region.new("ap-southeast-4", "Asia Pacific (Melbourne)"),
        Region.new("ap-southeast-5", "Asia Pacific (Malaysia)"),
        Region.new("ap-southeast-6", "Asia Pacific (New Zealand)"),
        Region.new("ap-southeast-7", "Asia Pacific (Thailand)"),
        Region.new("ap-northeast-1", "Asia Pacific (Tokyo)"),
        Region.new("ap-northeast-2", "Asia Pacific (Seoul)"),
        Region.new("ap-northeast-3", "Asia Pacific (Osaka)"),
        Region.new("ca-central-1", "Canada (Central)"),
        Region.new("ca-west-1", "Canada West (Calgary)"),
        Region.new("eu-central-1", "Europe (Frankfurt)"),
        Region.new("eu-central-2", "Europe (Zurich)"),
        Region.new("eu-west-1", "Europe (Ireland)"),
        Region.new("eu-west-2", "Europe (London)"),
        Region.new("eu-west-3", "Europe (Paris)"),
        Region.new("eu-south-1", "Europe (Milan)"),
        Region.new("eu-south-2", "Europe (Spain)"),
        Region.new("eu-north-1", "Europe (Stockholm)"),
        Region.new("il-central-1", "Israel (Tel Aviv)"),
        Region.new("me-south-1", "Middle East (Bahrain)"),
        Region.new("me-central-1", "Middle East (UAE)"),
        Region.new("mx-central-1", "Mexico (Central)"),
        Region.new("sa-east-1", "South America (Sao Paulo)"),
        Region.new("us-gov-east-1", "AWS GovCloud (US-East)"),
        Region.new("us-gov-west-1", "AWS GovCloud (US-West)"),
      ]

      WASABI_REGIONS = [
        Region.new("us-east-1", "US East 1 (N. Virginia)"),
        Region.new("us-east-2", "US East 2 (N. Virginia)"),
        Region.new("us-central-1", "US Central 1 (Texas)"),
        Region.new("us-west-1", "US West 1 (Oregon)"),
        Region.new("us-west-2", "US West 2 (San Jose)"),
        Region.new("ca-central-1", "CA Central 1 (Toronto)"),
        Region.new("eu-central-1", "EU Central 1 (Amsterdam)"),
        Region.new("eu-central-2", "EU Central 2 (Frankfurt)"),
        Region.new("eu-west-1", "EU West 1 (London)"),
        Region.new("eu-west-2", "EU West 2 (Paris)"),
        Region.new("eu-west-3", "EU West 3 (London)"),
        Region.new("eu-south-1", "EU South 1 (Milan)"),
        Region.new("ap-northeast-1", "AP Northeast 1 (Tokyo)"),
        Region.new("ap-northeast-2", "AP Northeast 2 (Osaka)"),
        Region.new("ap-southeast-1", "AP Southeast 1 (Singapore)"),
        Region.new("ap-southeast-2", "AP Southeast 2 (Sydney)"),
      ]

      SPACES_REGIONS = [
        Region.new("nyc3", "NYC3 (New York)"),
        Region.new("sfo2", "SFO2 (San Francisco)"),
        Region.new("sfo3", "SFO3 (San Francisco)"),
        Region.new("atl1", "ATL1 (Atlanta)"),
        Region.new("ric1", "RIC1 (Richmond)"),
        Region.new("mkc1", "MKC1 (Kansas City)"),
        Region.new("tor1", "TOR1 (Toronto)"),
        Region.new("ams3", "AMS3 (Amsterdam)"),
        Region.new("fra1", "FRA1 (Frankfurt)"),
        Region.new("lon1", "LON1 (London)"),
        Region.new("blr1", "BLR1 (Bangalore)"),
        Region.new("sgp1", "SGP1 (Singapore)"),
        Region.new("syd1", "SYD1 (Sydney)"),
      ]

      HETZNER_REGIONS = [
        Region.new("fsn1", "Falkenstein (fsn1)"),
        Region.new("nbg1", "Nuremberg (nbg1)"),
        Region.new("hel1", "Helsinki (hel1)"),
      ]

      SCALEWAY_REGIONS = [
        Region.new("fr-par", "Paris (fr-par)"),
        Region.new("nl-ams", "Amsterdam (nl-ams)"),
        Region.new("pl-waw", "Warsaw (pl-waw)"),
        Region.new("it-mil", "Milan (it-mil)"),
      ]

      OVH_REGIONS = [
        Region.new("gra", "Gravelines (gra)"),
        Region.new("rbx", "Roubaix (rbx)"),
        Region.new("sbg", "Strasbourg (sbg)"),
        Region.new("eu-west-par", "Paris (eu-west-par)"),
        Region.new("eu-south-mil", "Milan (eu-south-mil)"),
        Region.new("de", "Frankfurt (de)"),
        Region.new("uk", "London (uk)"),
        Region.new("waw", "Warsaw (waw)"),
        Region.new("bhs", "Beauharnois (bhs)"),
        Region.new("ca-east-tor", "Toronto (ca-east-tor)"),
        Region.new("sgp", "Singapore (sgp)"),
        Region.new("ap-southeast-syd", "Sydney (ap-southeast-syd)"),
        Region.new("ap-south-mum", "Mumbai (ap-south-mum)"),
      ]

      ALL = [
        Provider.new("aws", "Amazon S3", "region",
          keys: "In the AWS console, go to IAM, open a user, and use Create access key on the Security credentials tab.",
          value_label: "Region",
          value_help: "The region the bucket was created in.",
          regions: AWS_REGIONS),
        Provider.new("r2", "Cloudflare R2", "account",
          keys: "On the R2 page in Cloudflare, click Manage next to API Tokens. Make a token that can read and write objects and copy its Access Key ID and Secret Access Key.",
          endpoint: "https://{value}.r2.cloudflarestorage.com",
          region: "auto",
          note: "R2 always uses auto as the region. A bucket created under a jurisdiction such as the EU has its own address, so paste the S3 API URL Cloudflare shows for that bucket.",
          value_label: "Account ID",
          value_help: "On the R2 overview page in Cloudflare. Pasting the whole S3 API URL works too.",
          placeholder: "Cloudflare account ID",
          host: "^([0-9a-f]{32})\\.r2\\.cloudflarestorage\\.com$"),
        Provider.new("b2", "Backblaze B2", "endpoint",
          keys: "Under B2 Cloud Storage, open Application Keys and click Add a New Application Key. The keyID is the access key and the applicationKey is the secret key.",
          note: "The master application key doesn't work with S3. Make a new key.",
          value_label: "Endpoint",
          value_help: "Listed as the S3 endpoint for your bucket on the Buckets page.",
          placeholder: "s3.us-west-004.backblazeb2.com",
          host: "^s3\\.([a-z0-9-]+)\\.backblazeb2\\.com$",
          region_from_host: true),
        Provider.new("wasabi", "Wasabi", "region",
          keys: "In the Wasabi console, open Access Keys and create a new one.",
          endpoint: "https://s3.{value}.wasabisys.com",
          value_label: "Region",
          value_help: "The region the bucket was created in.",
          regions: WASABI_REGIONS,
          host: "^s3\\.([a-z0-9-]+)\\.wasabisys\\.com$"),
        Provider.new("spaces", "DigitalOcean Spaces", "region",
          keys: "Open Spaces Object Storage, go to the Access Keys tab and click Create Access Key. The secret key is only shown once.",
          endpoint: "https://{value}.digitaloceanspaces.com",
          region: DEFAULT_REGION,
          note: "DigitalOcean wants S3 tools to use us-east-1 as the region. The datacenter comes from the endpoint.",
          value_label: "Datacenter",
          value_help: "The datacenter the bucket is in.",
          regions: SPACES_REGIONS,
          host: "^([a-z0-9]+)\\.digitaloceanspaces\\.com$"),
        Provider.new("hetzner", "Hetzner Object Storage", "region",
          keys: "In the Hetzner Console, open your project, go to Security, then S3 Credentials, and click Generate credentials. The secret key is only shown once.",
          endpoint: "https://{value}.your-objectstorage.com",
          note: "S3 credentials belong to one project, so make them in the project that has your bucket.",
          value_label: "Location",
          value_help: "The location the bucket was created in.",
          regions: HETZNER_REGIONS,
          host: "^([a-z0-9]+)\\.your-objectstorage\\.com$"),
        Provider.new("scaleway", "Scaleway Object Storage", "region",
          keys: "In the Scaleway console, open IAM & API keys, go to the API keys tab and click Generate API key. The secret key is only shown once.",
          endpoint: "https://s3.{value}.scw.cloud",
          note: "When Scaleway asks about Object Storage, pick the project your bucket is in.",
          value_label: "Region",
          value_help: "The region the bucket was created in.",
          regions: SCALEWAY_REGIONS,
          host: "^s3\\.([a-z-]+)\\.scw\\.cloud$"),
        Provider.new("ovh", "OVHcloud Object Storage", "region",
          keys: "In Public Cloud, open your project, then Object Storage, then the Users tab. The access key is listed there. The user's menu has Show secret key.",
          endpoint: "https://s3.{value}.io.cloud.ovh.net",
          value_label: "Region",
          value_help: "The region the bucket was created in.",
          regions: OVH_REGIONS,
          host: "^s3\\.([a-z-]+)\\.io\\.cloud\\.ovh\\.net$"),
        Provider.new("linode", "Akamai (Linode) Object Storage", "endpoint",
          keys: "In Cloud Manager, open Object Storage, go to the Access Keys tab and click Create Access Key. Give it the region your bucket is in. The secret key is only shown once.",
          region: "us",
          note: "Some regions have more than one endpoint, so copy the one Akamai shows for your bucket.",
          value_label: "S3 endpoint",
          value_help: "The S3 hostname for the bucket's region. Cloud Manager lists it with your access keys.",
          placeholder: "us-sea-9.linodeobjects.com",
          host: "^([a-z0-9-]+)\\.linodeobjects\\.com$"),
        Provider.new("vultr", "Vultr Object Storage", "endpoint",
          keys: "In the Vultr console, go to Products, Cloud Storage, Object Storage, pick your subscription, and look under S3 Credentials on its Overview.",
          region: DEFAULT_REGION,
          value_label: "Hostname",
          value_help: "Listed under S3 Credentials next to the access key and secret key.",
          placeholder: "ewr1.vultrobjects.com",
          host: "^([a-z0-9]+)\\.vultrobjects\\.com$"),
        Provider.new("minio", "MinIO or self-hosted", "endpoint",
          keys: "Use an access key made for Hot Dish in the MinIO console, or the keys whoever runs the server gave you.",
          path_style: true,
          note: "Path-style URLs are on because most self-hosted stores need them. If the server uses a region other than us-east-1, change it under Endpoint, region and path style.",
          value_label: "Server URL",
          value_help: "The address of the S3 API, with the port if it isn't the default.",
          placeholder: "https://minio.example.com:9000"),
        Provider.new("other", "Other S3-compatible storage", "none",
          keys: "Use the access key and secret key from your provider. Fill in the endpoint, region and path style below from their docs."),
      ]

      def self.find(id : String) : Provider?
        ALL.find { |provider| provider.id == id }
      end

      def self.find!(id : String) : Provider
        find(id) || ALL.last
      end

      def self.options : Array({String, String})
        ALL.map { |provider| {provider.id, provider.label} }
      end

      def self.catalog_json : String
        ALL.to_json
      end

      def self.infer(endpoint : String) : String
        detect(endpoint, "").id
      end

      def self.detect(endpoint : String, region : String) : Detected
        raw = endpoint.strip
        return Detected.new("aws", listed(find!("aws"), region)) if raw.empty?
        host = host_of(raw)
        return Detected.new("other", "") unless host
        return Detected.new("wasabi", "us-east-1") if host == "s3.wasabisys.com"
        ALL.each do |provider|
          found = matching(provider, raw, host, region)
          return found if found
        end
        return Detected.new("r2", normalize_url(raw)) if host.ends_with?(".r2.cloudflarestorage.com")
        return Detected.new("wasabi", listed(find!("wasabi"), region)) if host.ends_with?(".wasabisys.com")
        return Detected.new("ovh", listed(find!("ovh"), region)) if host.ends_with?(".cloud.ovh.net")
        Detected.new("other", "")
      end

      private def self.matching(provider : Provider, raw : String, host : String, region : String) : Detected?
        match = provider.host_regex.try(&.match(host))
        return unless match
        case provider.kind
        when "region"
          code = match[1]
          Detected.new(provider.id, provider.regions.any? { |item| item.code == code } ? code : listed(provider, region))
        when "account"
          Detected.new(provider.id, match[1])
        else
          Detected.new(provider.id, host)
        end
      end

      def self.value_for(provider : Provider, endpoint : String, region : String) : String?
        detected = detect(endpoint, region)
        return detected.value if detected.id == provider.id
        return "" if provider.id == "other"
        return normalize_url(endpoint) if provider.host.nil? && provider.kind == "endpoint" && detected.id == "other" && !endpoint.strip.empty?
        nil
      end

      def self.endpoint_for(provider : Provider, value : String) : String
        value = value.strip
        case provider.kind
        when "region"
          return "" if provider.endpoint.empty? || value.empty?
          provider.endpoint.sub("{value}", value)
        when "account"
          return "" if value.empty?
          value.includes?('.') || value.includes?("://") ? normalize_url(value) : provider.endpoint.sub("{value}", value)
        when "endpoint"
          value.empty? ? "" : normalize_url(value)
        else
          ""
        end
      end

      def self.region_for(provider : Provider, value : String, current : String) : String
        if fixed = provider.region
          return fixed
        end
        return value.strip if provider.kind == "region" && !value.strip.empty?
        if provider.region_from_host
          host = host_of(value)
          match = host && provider.host_regex.try(&.match(host))
          return match[1] if match
        end
        current.strip.empty? ? DEFAULT_REGION : current
      end

      def self.normalize_url(raw : String) : String
        text = raw.strip
        text = "https://#{text}" unless text.includes?("://")
        uri = URI.parse(text)
        host = uri.host
        return raw.strip if host.nil? || host.empty?
        port = uri.port ? ":#{uri.port}" : ""
        "#{uri.scheme}://#{host}#{port}"
      rescue URI::Error
        raw.strip
      end

      private def self.host_of(raw : String) : String?
        text = raw.strip
        return if text.empty?
        text = "https://#{text}" unless text.includes?("://")
        URI.parse(text).host.try(&.downcase).presence
      rescue URI::Error
        nil
      end

      private def self.listed(provider : Provider, region : String) : String
        provider.regions.any? { |item| item.code == region } ? region : ""
      end
    end
  end
end

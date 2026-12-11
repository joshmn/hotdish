require "../forms/settings_form"

module Hotdish
  module Web
    module Presenters
      record S3Fields,
        provider : S3::Providers::Provider,
        options : Array(S3::Providers::Provider),
        catalog : String,
        value : String,
        matched : Bool,
        advanced : Bool,
        fields : Array(Forms::SettingsForm::Field),
        advanced_fields : Array(Forms::SettingsForm::Field) do
        def self.build(card : Forms::SettingsForm::Card, values : Hash(String, String)) : self
          provider = S3::Providers.find!(values["s3.provider"]? || "other")
          matched = S3::Providers.value_for(provider, values["s3.endpoint"]? || "", values["s3.region"]? || "")
          fields = card.fields.to_h { |field| {field.key, field} }
          primary = ["s3.bucket", "s3.prefix", "s3.access_key", "s3.secret_key"].compact_map { |key| fields[key]? }
          advanced = ["s3.endpoint", "s3.region", "s3.path_style"].compact_map { |key| fields[key]? }
          new(provider, S3::Providers::ALL, S3::Providers.catalog_json, matched || "", !matched.nil?, provider.id == "other" || matched.nil?, primary, advanced)
        end
      end
    end
  end
end

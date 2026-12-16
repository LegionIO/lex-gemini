# frozen_string_literal: true

require 'faraday'
require 'legion/json'
require 'legion/logging'
require 'uri'

module Legion
  module Extensions
    module Gemini
      module Helpers
        class ModelArmorClient
          include Legion::JSON::Helper
          include Legion::Logging::Helper

          class Error < StandardError; end

          def initialize(project_id:, location:, template_id:, access_token:)
            unless location.is_a?(String) && location.match?(/\A[a-z][a-z0-9-]*\z/)
              raise ArgumentError, 'Model Armor location must be a regional endpoint identifier'
            end

            project = URI.encode_www_form_component(project_id)
            template = URI.encode_www_form_component(template_id)
            @path = "/v1/projects/#{project}/locations/#{location}/templates/#{template}:sanitizeUserPrompt"
            @connection = Faraday.new(url: "https://modelarmor.#{location}.rep.googleapis.com") do |connection|
              connection.headers['Authorization'] = "Bearer #{access_token}"
              connection.headers['Content-Type'] = 'application/json'
              connection.options.open_timeout = 10
              connection.options.timeout = 30
            end
          end

          def sanitize_user_prompt(content:)
            response = @connection.post(@path, json_dump({ userPromptData: { text: content } }))
            raise Error, "Model Armor request failed (HTTP #{response.status})" unless response.success?

            json_load(response.body)
          rescue Legion::JSON::ParseError => e
            log.error("Model Armor JSON decoding failed (#{e.class}); response body omitted")
            raise Error, "Model Armor returned invalid JSON (#{e.class})", cause: nil
          end
        end
      end
    end
  end
end

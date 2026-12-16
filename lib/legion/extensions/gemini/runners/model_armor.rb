# frozen_string_literal: true

require 'legion/extensions/gemini/helpers/model_armor_client'

module Legion
  module Extensions
    module Gemini
      module Runners
        module ModelArmor
          include Legion::Extensions::Helpers::Lex if defined?(Legion::Extensions::Helpers::Lex)

          def check_content(content:, project_id:, location:, template_id:, access_token:, **)
            client = Legion::Extensions::Gemini::Helpers::ModelArmorClient.new(
              project_id: project_id, location: location, template_id: template_id, access_token: access_token
            )
            body = client.sanitize_user_prompt(content: content)
            result = body[:sanitizationResult] if body.is_a?(Hash)
            unless result.is_a?(Hash) && result[:invocationResult] == 'SUCCESS' &&
                   %w[NO_MATCH_FOUND MATCH_FOUND].include?(result[:filterMatchState]) && result[:filterResults].is_a?(Hash)
              raise Legion::Extensions::Gemini::Helpers::ModelArmorClient::Error,
                    'Model Armor evaluation was incomplete or malformed'
            end

            reasons = model_armor_filter_reasons(filter_results: result[:filterResults])
            { result: { blocked: result[:filterMatchState] == 'MATCH_FOUND' || !reasons.empty?,
                        reasons: reasons, provider: :gcp, raw: body } }
          end

          private

          def model_armor_filter_reasons(filter_results:)
            filter_results.flat_map do |name, filter|
              matched = model_armor_match_found?(filter: filter)
              raise Legion::Extensions::Gemini::Helpers::ModelArmorClient::Error, 'Model Armor returned a filter without a match state' if matched.nil?
              next [] unless matched

              categories = filter.dig(:raiFilterResult, :raiFilterTypeResults) if name == :rai
              next [name.to_s] unless categories.is_a?(Hash)

              matches = categories.filter_map do |category, result|
                category.to_s if model_armor_match_found?(filter: result)
              end
              matches.empty? ? [name.to_s] : matches
            end
          end

          def model_armor_match_found?(filter:)
            raise Legion::Extensions::Gemini::Helpers::ModelArmorClient::Error, 'Model Armor returned a malformed filter' unless filter.is_a?(Hash)

            if (filter.key?(:executionState) && filter[:executionState] != 'EXECUTION_SUCCESS') ||
               (filter.key?(:matchState) && !%w[NO_MATCH_FOUND MATCH_FOUND].include?(filter[:matchState]))
              raise Legion::Extensions::Gemini::Helpers::ModelArmorClient::Error, 'Model Armor returned an incomplete filter'
            end

            matched = filter[:matchState] == 'MATCH_FOUND' if filter.key?(:matchState)
            filter.each_value do |value|
              next unless value.is_a?(Hash)

              nested_match = model_armor_match_found?(filter: value)
              matched ||= nested_match unless nested_match.nil?
            end
            matched
          end
        end
      end
    end
  end
end

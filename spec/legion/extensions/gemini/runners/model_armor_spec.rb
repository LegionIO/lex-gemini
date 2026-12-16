# frozen_string_literal: true

RSpec.describe Legion::Extensions::Gemini::Runners::ModelArmor do
  let(:runner) { Object.new.extend(described_class) }
  let(:http_stubs) { Faraday::Adapter::Test::Stubs.new }
  let(:endpoint) do
    'https://modelarmor.us-central1.rep.googleapis.com/v1/projects/example-project/locations/us-central1/templates/prompt-safety:sanitizeUserPrompt'
  end
  let(:arguments) do
    { content: 'A quoted "prompt" with Unicode: café', project_id: 'example-project', location: 'us-central1',
      template_id: 'prompt-safety', access_token: 'test-oauth-token' }
  end
  let(:response_body) do
    { sanitizationResult: { filterMatchState: 'NO_MATCH_FOUND', invocationResult: 'SUCCESS',
                            filterResults: { pi_and_jailbreak: { piAndJailbreakFilterResult: {
                              executionState: 'EXECUTION_SUCCESS', matchState: 'NO_MATCH_FOUND'
                            } } } } }
  end
  let(:error_class) { Legion::Extensions::Gemini::Helpers::ModelArmorClient::Error }

  around do |example|
    previous_options = Faraday.default_connection_options
    Faraday.default_connection_options = {
      builder: Faraday::RackBuilder.new { |builder| builder.adapter :test, http_stubs }
    }
    example.run
  ensure
    Faraday.default_connection_options = previous_options
  end

  def serve_response(body:, status: 200)
    http_stubs.post(endpoint) { [status, { 'Content-Type' => 'application/json' }, Legion::JSON.dump(body)] }
  end

  it 'sends text to the regional template with bearer auth and returns a completed safe decision' do
    http_stubs.post(endpoint) do |request|
      expect(request.request_headers['Authorization']).to eq('Bearer test-oauth-token')
      expect(request.request_headers['Content-Type']).to eq('application/json')
      expect(request.url.query).to be_nil
      expect(Legion::JSON.load(request.body)).to eq(userPromptData: { text: arguments[:content] })
      [200, { 'Content-Type' => 'application/json' }, Legion::JSON.dump(response_body)]
    end

    expect(runner.check_content(**arguments)).to eq(
      result: { blocked: false, reasons: [], provider: :gcp, raw: response_body }
    )
    http_stubs.verify_stubbed_calls
  end

  it 'reports the matched RAI categories and prompt injection from native nested filter results' do
    response_body[:sanitizationResult].merge!(
      filterMatchState: 'MATCH_FOUND',
      filterResults:    {
        rai:              { raiFilterResult: {
          executionState: 'EXECUTION_SUCCESS', matchState: 'MATCH_FOUND',
          raiFilterTypeResults: {
            dangerous: { matchState: 'MATCH_FOUND' }, sexually_explicit: { matchState: 'MATCH_FOUND' },
            hate_speech: { matchState: 'MATCH_FOUND' }, harassment: { matchState: 'MATCH_FOUND' }
          }
        } },
        pi_and_jailbreak: { piAndJailbreakFilterResult: { executionState: 'EXECUTION_SUCCESS', matchState: 'MATCH_FOUND' } },
        malicious_uris:   { maliciousUriFilterResult: { executionState: 'EXECUTION_SUCCESS', matchState: 'NO_MATCH_FOUND' } }
      }
    )
    serve_response(body: response_body)

    expect(runner.check_content(**arguments)[:result]).to eq(
      blocked: true, reasons: %w[dangerous sexually_explicit hate_speech harassment pi_and_jailbreak],
      provider: :gcp, raw: response_body
    )
  end

  %i[inspectResult deidentifyResult redactResult].each do |variant|
    it "blocks sensitive data found in #{variant}" do
      response_body[:sanitizationResult].merge!(
        filterMatchState: 'MATCH_FOUND',
        filterResults:    { sdp: { sdpFilterResult: { variant => {
          executionState: 'EXECUTION_SUCCESS', matchState: 'MATCH_FOUND'
        } } } }
      )
      serve_response(body: response_body)

      expect(runner.check_content(**arguments)[:result]).to include(blocked: true, reasons: ['sdp'])
    end
  end

  { malicious_uris: :maliciousUriFilterResult, csam: :csamFilterFilterResult, virus_scan: :virusScanFilterResult }.each do |name, field|
    it "blocks a matched #{name} filter" do
      response_body[:sanitizationResult].merge!(
        filterMatchState: 'MATCH_FOUND',
        filterResults:    { name => { field => { executionState: 'EXECUTION_SUCCESS', matchState: 'MATCH_FOUND' } } }
      )
      serve_response(body: response_body)

      expect(runner.check_content(**arguments)[:result]).to include(blocked: true, reasons: [name.to_s])
    end
  end

  it 'does not ignore a nested match when the aggregate decision is inconsistent' do
    response_body[:sanitizationResult][:filterResults][:pi_and_jailbreak][:piAndJailbreakFilterResult][:matchState] = 'MATCH_FOUND'
    serve_response(body: response_body)

    expect(runner.check_content(**arguments)[:result]).to include(blocked: true, reasons: ['pi_and_jailbreak'])
  end

  %w[PARTIAL FAILURE INVOCATION_RESULT_UNSPECIFIED].each do |invocation|
    it "raises instead of allowing an #{invocation} evaluation" do
      response_body[:sanitizationResult][:invocationResult] = invocation
      response_body[:sanitizationResult][:sanitizationMetadata] = { ignorePartialInvocationFailures: true }
      serve_response(body: response_body)

      expect { runner.check_content(**arguments) }.to raise_error(error_class, /incomplete or malformed/)
    end
  end

  %i[invocationResult filterMatchState filterResults].each do |field|
    it "rejects an incomplete result missing #{field}" do
      response_body[:sanitizationResult].delete(field)
      serve_response(body: response_body)

      expect { runner.check_content(**arguments) }.to raise_error(error_class, /incomplete or malformed/)
    end
  end

  it 'rejects an unknown overall match state' do
    response_body[:sanitizationResult][:filterMatchState] = 'FILTER_MATCH_STATE_UNSPECIFIED'
    serve_response(body: response_body)

    expect { runner.check_content(**arguments) }.to raise_error(error_class, /incomplete or malformed/)
  end

  it 'rejects an empty filter rather than treating it as safe' do
    response_body[:sanitizationResult][:filterResults][:pi_and_jailbreak] = {}
    serve_response(body: response_body)

    expect { runner.check_content(**arguments) }.to raise_error(error_class, /without a match state/)
  end

  it 'rejects an HTTP-success error envelope' do
    serve_response(body: { error: { message: 'not evaluated' } })

    expect { runner.check_content(**arguments) }.to raise_error(error_class, /incomplete or malformed/)
  end

  it 'rejects malformed filter results' do
    response_body[:sanitizationResult][:filterResults][:pi_and_jailbreak] = 'not a filter'
    serve_response(body: response_body)

    expect { runner.check_content(**arguments) }.to raise_error(error_class, /malformed filter/)
  end

  it 'rejects a skipped filter even when the aggregate invocation claims success' do
    response_body[:sanitizationResult][:filterResults][:pi_and_jailbreak][:piAndJailbreakFilterResult][:executionState] = 'EXECUTION_SKIPPED'
    serve_response(body: response_body)

    expect { runner.check_content(**arguments) }.to raise_error(error_class, /incomplete filter/)
  end

  it 'rejects a filter with an unknown match state' do
    response_body[:sanitizationResult][:filterResults][:pi_and_jailbreak][:piAndJailbreakFilterResult][:matchState] = 'FILTER_MATCH_STATE_UNSPECIFIED'
    serve_response(body: response_body)

    expect { runner.check_content(**arguments) }.to raise_error(error_class, /incomplete filter/)
  end

  [302, 401, 403, 429, 500].each do |status|
    it "raises on HTTP #{status} without exposing the response body" do
      serve_response(body: { error: { message: 'sensitive provider detail' } }, status: status)

      expect { runner.check_content(**arguments) }.to raise_error(error_class, "Model Armor request failed (HTTP #{status})")
    end
  end

  it 'rejects invalid JSON without embedding the response body in the exception' do
    http_stubs.post(endpoint) { [200, {}, 'sensitive invalid JSON'] }

    expect { runner.check_content(**arguments) }.to raise_error(error_class) { |error|
      expect(error.message).to include('invalid JSON')
      expect(error.message).not_to include('sensitive')
      expect(error.cause).to be_nil
    }
  end

  [Faraday::TimeoutError, Faraday::ConnectionFailed].each do |failure|
    it "propagates #{failure} rather than reporting safe content" do
      http_stubs.post(endpoint) { raise failure, 'request failed' }

      expect { runner.check_content(**arguments) }.to raise_error(failure)
    end
  end

  it 'rejects a location that could redirect bearer credentials to another host' do
    expect do
      runner.check_content(**arguments, location: 'attacker.example/path#')
    end.to raise_error(ArgumentError, /regional endpoint identifier/)
  end

  it 'encodes resource identifiers without allowing path or query injection' do
    encoded_endpoint = 'https://modelarmor.us-central1.rep.googleapis.com/v1/projects/project%2Fother/locations/us-central1/templates/template%3Fkey%3Dstolen:sanitizeUserPrompt'
    http_stubs.post(encoded_endpoint) do |request|
      expect(request.url.query).to be_nil
      [200, {}, Legion::JSON.dump(response_body)]
    end

    expect(runner.check_content(**arguments, project_id: 'project/other', template_id: 'template?key=stolen')[:result]).to include(blocked: false)
    http_stubs.verify_stubbed_calls
  end
end

# frozen_string_literal: true

require 'yaml'
require 'tmpdir'
require 'open3'

# Exercise the scripts shipped in the action and reusable workflow without GHCR credentials.
action = YAML.load_file('.github/actions/install-workstation/action.yml')
setup = action.fetch('runs').fetch('steps').find { |s| s['name'].include?('Policyfile') }.fetch('run')
workflow = YAML.load_file('.github/workflows/publish-cookbook-oci.yml')
job = workflow.fetch('jobs').fetch('publish_oci')
abort 'OCI failures are masked' if job['continue-on-error']
publish = job.fetch('steps').find { |s| s['name'].start_with?('Publish the signed') }.fetch('run')

Dir.mktmpdir do |dir|
  env = { 'GITHUB_ENV' => File.join(dir, 'env'), 'GIT_CONFIG_COUNT' => '1',
          'GIT_CONFIG_KEY_0' => 'test.original', 'GIT_CONFIG_VALUE_0' => 'preserved' }
  system(env, 'bash', '-ec', setup, exception: true)
  File.readlines(env['GITHUB_ENV'], chomp: true).each do |line|
    key, value = line.split('=', 2)
    env[key] = value
  end
  %w[test.original maintenance.auto].zip(%w[preserved false]).each do |key, value|
    actual = IO.popen(env, ['git', 'config', '--get', key], &:read).strip
    abort "Unexpected #{key}: #{actual}" unless actual == value
  end

  digest = "sha256:#{'a' * 64}"
  env = { 'DIGEST' => digest, 'VERSION' => '1.0.0', 'REPOSITORY' => 'ghcr.io/example/test',
          'BUNDLE' => 'bundle.json', 'GITHUB_STEP_SUMMARY' => 'summary' }
  File.write(File.join(dir, 'bundle.json'), '{"mediaType":"test"}')
  mocks = <<~'BASH'
    sleep() { echo "$1" >> delays; }
    oras() {
      echo "$1" >> calls
      if [[ $1 == "$FAIL_AT" ]] && (( $(grep -c "^$1$" calls) <= FAILURES )); then
        echo "$MESSAGE" >&2
        return 17
      fi
    }
  BASH
  [
    ['none', 0, '', 0, 'cp attach attach tag', ''],
    ['attach', 1, "Error response from registry: #{digest}: not found", 0, 'cp attach attach attach tag', '5'],
    ['cp', 2, 'unexpected status: 503 Service Unavailable', 0, 'cp cp cp attach attach tag', '5 10'],
    ['cp', 1, 'response status code 503: Service Unavailable', 0, 'cp cp attach attach tag', '5'],
    ['cp', 1, 'unexpected status from HEAD request to https://ghcr.io/foo: 502 Bad Gateway', 0, 'cp cp attach attach tag', '5'],
    ['cp', 1, 'context deadline exceeded', 0, 'cp cp attach attach tag', '5'],
    ['tag', 1, '429 Too Many Requests', 0, 'cp attach attach tag tag', '5'],
    ['attach', 4, 'i/o timeout', 17, 'cp attach attach attach attach', '5 10 20'],
    ['cp', 4, '403 Forbidden', 17, 'cp', ''],
    ['attach', 4, 'file not found', 17, 'cp attach', '']
  ].each do |operation, failures, message, code, calls, delays|
    %w[calls delays summary].each { |name| File.write(File.join(dir, name), '') }
    scenario = env.merge('FAIL_AT' => operation, 'FAILURES' => failures.to_s, 'MESSAGE' => message)
    log, status = Open3.capture2e(scenario, 'bash', '-ec', mocks + publish, chdir: dir)
    abort "#{message}: #{log}" unless status.exitstatus == code
    { 'calls' => calls, 'delays' => delays }.each do |name, expected|
      actual = File.read(File.join(dir, name)).split.join(' ')
      abort "#{message}: unexpected #{name}: #{actual}" unless actual == expected
    end
    abort 'Wrong publication summary' unless File.empty?(File.join(dir, 'summary')) == !status.success?
  end
end
puts 'Policyfile and OCI checks passed'

lint = YAML.load_file('.github/workflows/lint-unit.yml')
steps = lint.fetch('jobs').fetch('rspec').fetch('steps')
check = steps.find { |step| step['name'] == 'Check chefignore' }.fetch('run')
Dir.mktmpdir do |dir|
  # Repositories without cookbook metadata can also call lint-unit.
  system('ruby', '-e', check, chdir: dir, exception: true)
  File.write(File.join(dir, 'metadata.rb'), '')
  [
    [nil, false],
    ["# vendor/*\nspec\n", false],
    ['vendor/bundle/*.rb', false],
    ['vendor/*', true],
    ["  vendor/bundle/**  \n", true]
  ].each do |contents, expected|
    File.write(File.join(dir, 'chefignore'), contents) if contents
    log, status = Open3.capture2e('ruby', '-e', check, chdir: dir)
    abort "Unexpected chefignore result for #{contents.inspect}: #{log}" unless status.success? == expected
    abort 'Missing chefignore guidance' unless expected || log.include?('Add vendor/* to chefignore')
  end
end
puts 'Chefignore checks passed'

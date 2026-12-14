require_relative '../fastlane/lib/journal_testflight_runner'

Dir.mktmpdir('journal-testflight-runner-') do |directory|
  root = File.join(directory, 'root')
  work_root = File.join(directory, 'work')
  state_dir = File.join(directory, 'state')
  FileUtils.mkdir_p(root)
  runner = JournalRelease::TestFlightRunner.new(root: root, work_root: work_root, state_dir: state_dir)
  current = File.join(work_root, 'current')
  export = File.join(current, 'export')
  FileUtils.mkdir_p(export)
  ipa = File.join(export, 'Journal.ipa')
  File.binwrite(ipa, 'offline runner fixture')
  metadata = {
    'schema_version' => '1',
    'status' => 'active',
    'version' => '1.0',
    'build' => '202612140122',
    'source_sha' => 'a' * 40,
    'lui_package' => File.join(root, '.ci-deps/lui-test/platform/apple'),
    'created_utc' => Time.now.utc.iso8601
  }
  File.write(File.join(current, 'release.json'), JSON.pretty_generate(metadata) + "\n")
  sha256 = Digest::SHA256.file(ipa).hexdigest
  package = {
    'app_id' => JournalRelease::APP_ID,
    'version' => metadata.fetch('version'),
    'build' => metadata.fetch('build'),
    'ipa_sha256' => sha256,
    'source_sha' => metadata.fetch('source_sha')
  }
  apple_id = '60970969-db2a-4535-bea3-b06a296e6800'
  key = Digest::SHA256.hexdigest([JournalRelease::APP_ID, metadata.fetch('version'), metadata.fetch('build')].join('/'))
  FileUtils.mkdir_p(state_dir)
  File.write(File.join(state_dir, "#{key}-0001.json"), JSON.pretty_generate(package.merge(
    'mode' => 'publish', 'status' => 'tool_reported_success', 'upload_accepted' => true
  )) + "\n")

  verify_calls = []
  publish_calls = []
  inspect_calls = []
  JournalRelease.define_singleton_method(:verify_export!) do |*_args, **kwargs|
    verify_calls << kwargs
    package
  end
  JournalRelease.define_singleton_method(:publish!) do |**kwargs|
    publish_calls << kwargs
    raise 'accepted upload was uploaded twice'
  end
  JournalRelease.define_singleton_method(:inspect_testflight!) do |**kwargs|
    inspect_calls << kwargs
    {'status' => 'published_to_logseq_team', 'apple_upload_id' => apple_id}
  end

  visible_calls = []
  runner.define_singleton_method(:visible_apple_receipt) do |value|
    visible_calls << value
    apple_id
  end
  final_dir = runner.run!
  raise 'accepted upload did not look up its visible Apple receipt' unless visible_calls.length == 1 && visible_calls.first['build'] == metadata.fetch('build')
  raise 'accepted upload did not resume through its Apple receipt' unless inspect_calls.length == 1 &&
    inspect_calls.first[:apple_id] == apple_id && inspect_calls.first[:state_dir] == state_dir
  raise 'publish recovery re-verified local artifacts' unless verify_calls.empty?
  raise 'publish was called for an accepted upload' unless publish_calls.empty?
  summary = JSON.parse(File.read(File.join(final_dir, 'release-summary.json')))
  raise 'release summary was not written' unless summary['status'] == 'published_to_logseq_team' && summary['ipa_sha256'] == sha256
end

puts 'TestFlight runner recovery regression passed'

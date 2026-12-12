require_relative '../fastlane/lib/journal_release'

version = '1.0'
build = '42'
source_sha = 'a' * 40
info = JournalRelease.read_plist(File.join(JournalRelease::ROOT, 'apple/Info.plist')).merge(
  'CFBundleShortVersionString'=>version, 'CFBundleVersion'=>build, 'DTPlatformName'=>'iphoneos',
  'JournalSourceRevision'=>source_sha, 'JournalBuildMode'=>'experimental-host-restamp',
  'JournalCrossABIValidated'=>false
)
validate = ->(plist) { JournalRelease.validate_info!(plist, version: version, build: build, source_sha: source_sha, experimental: true) }
validate.call(info)
%w[BGTaskSchedulerPermittedIdentifiers UIBackgroundModes].each do |key|
  incomplete = info.reject { |name, _| name == key }
  begin
    validate.call(incomplete)
    raise "Accepted a bundle without #{key}"
  rescue JournalRelease::Failure => error
    raise unless error.message.include?(key)
  end
end
puts 'Journal release background refresh plist checks passed'

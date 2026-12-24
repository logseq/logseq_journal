#!/usr/bin/env ruby
require 'base64'
require 'securerandom'
require 'shellwords'
require_relative 'lib/journal_release'

module JournalTestFlightSigning
  WWDR_G3_SHA256 = 'dcf21878c77f4198e4b4614f03d696d89c66c66008d4244e1b99161aac91601f'.freeze
  SECURITY = '/usr/bin/security'.freeze
  LOGIN_KEYCHAIN = File.expand_path('~/Library/Keychains/login.keychain-db')
  XCODE_PROFILES = File.expand_path('~/Library/Developer/Xcode/UserData/Provisioning Profiles')

  def self.security!(*args)
    JournalRelease.run!(SECURITY, *args)
  end

  def self.private_security!(stage, *args)
    # security's interactive mode reads arguments from stdin, keeping passwords
    # out of process arguments. Its output can contain input, so never print it.
    raise JournalRelease::Failure, "Invalid input for #{stage}" if args.any? { |arg| arg.match?(/[\r\n\0]/) }
    _, _, status = Open3.capture3(SECURITY, '-i', stdin_data: Shellwords.join(args) + "\n")
    raise JournalRelease::Failure, "#{stage} failed (security #{status.exitstatus})" unless status.success?
  end

  def self.signing_secret!(name)
    value = ENV.delete(name)
    raise JournalRelease::Failure, "#{name} is required in the process environment" if value.nil? || value.empty?
    value.dup
  end

  def self.fetch_profile_contents!(identifier)
    require 'spaceship'
    api_key = JournalRelease.asc_api_key!
    begin
      JournalRelease.connect_api_login!(api_key)
      profiles = Spaceship::ConnectAPI::Profile.all(
        filter: {
          profileType: Spaceship::ConnectAPI::Profile::ProfileType::IOS_APP_STORE,
          profileState: Spaceship::ConnectAPI::Profile::ProfileState::ACTIVE
        },
        includes: 'bundleId,certificates'
      ).select do |profile|
        profile.bundle_id&.identifier == identifier && profile.valid?
      end
      raise JournalRelease::Failure, "No active iOS App Store profile exists for #{identifier}" if profiles.empty?
      profiles.map do |profile|
        content = profile.profile_content.to_s
        raise JournalRelease::Failure, "ASC returned no profile content for #{identifier}" if content.empty?
        [Time.parse(profile.expiration_date), Base64.decode64(content)]
      end.sort_by(&:first).reverse.map(&:last)
    ensure
      JournalRelease.wipe_api_key(api_key) if api_key
    end
  end

  def self.profile_certificate_sha1s(profile)
    profile.fetch('DeveloperCertificates').map do |certificate|
      data = certificate.respond_to?(:string) ? certificate.string : certificate
      Digest::SHA1.hexdigest(data).upcase
    end
  end

  def self.select_profile!(contents, certificate_sha1s:, identifier:, directory:)
    candidates = contents.filter_map do |content|
      candidate = nil
      Tempfile.create(['profile-', '.mobileprovision'], directory, binmode: true) do |file|
        file.write(content)
        file.flush
        profile = JournalRelease.profile_plist!(file.path)
        if (profile_certificate_sha1s(profile) & certificate_sha1s).any?
          expiration = profile.fetch('ExpirationDate')
          expiration_time = expiration.respond_to?(:to_time) ? expiration.to_time : Time.parse(expiration.to_s)
          candidate = [expiration_time, content, profile]
        end
      end
      candidate
    end
    selected = candidates.max_by(&:first)
    raise JournalRelease::Failure, "No active iOS App Store profile for #{identifier} contains the imported distribution certificate" unless selected
    selected[1, 2]
  end

  def self.install_profile!(source, destination)
    FileUtils.mkdir_p(XCODE_PROFILES)
    Tempfile.create('.journal-testflight-', XCODE_PROFILES, binmode: true) do |file|
      IO.copy_stream(source, file)
      file.flush
      File.link(file.path, destination)
    end
  end

  def self.wwdr_g3!(dir)
    contents = File.dirname(JournalRelease.run!('/usr/bin/xcode-select', '-p').strip)
    Dir.glob('SharedFrameworks/*.framework/Resources/AppleWWDR*.cer', base: contents).each do |path|
      data = File.binread(File.join(contents, path))
      next unless Digest::SHA256.hexdigest(data) == WWDR_G3_SHA256

      intermediate = File.join(dir, 'AppleWWDRCAG3.cer')
      File.binwrite(intermediate, data)
      security!('verify-cert', '-L', '-c', intermediate, '-p', 'basic')
      return intermediate
    end
    raise JournalRelease::Failure, 'The selected Xcode does not contain the Apple WWDR G3 certificate'
  end

  def self.run(command)
    umask_before = File.umask(0o077)
    lock_path = File.expand_path('~/Library/Caches/com.logseq.journal/testflight-signing.lock')
    FileUtils.mkdir_p(File.dirname(lock_path))
    File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
      raise JournalRelease::Failure, 'Another Journal signing command is running for this user' unless lock.flock(File::LOCK_EX | File::LOCK_NB)
      Dir.mktmpdir('journal-testflight-signing-') { |dir| with_signing(dir, command) }
    end
  ensure
    File.umask(umask_before)
  end

  def self.with_signing(dir, command)
    keychain = File.join(dir, 'release.keychain-db')
    profile_path = File.join(dir, 'Journal.mobileprovision')
    share_profile_path = File.join(dir, 'JournalShare.mobileprovision')
    p12_path = File.join(dir, 'distribution.p12')
    keychain_password = SecureRandom.hex(32)
    installed_profiles = {}
    login_intermediate_was_missing = false
    keychain_created = false

    p12_b64 = signing_secret!('JOURNAL_IOS_DISTRIBUTION_P12_BASE64')
    p12_password = signing_secret!('JOURNAL_IOS_DISTRIBUTION_P12_PASSWORD')
    entitlements = {
      'application-identifier' => "#{JournalRelease::TEAM}.#{JournalRelease::BUNDLE}",
      'com.apple.developer.team-identifier' => JournalRelease::TEAM,
      'get-task-allow' => false,
      'beta-reports-active' => true,
      'keychain-access-groups' => ["#{JournalRelease::TEAM}.#{JournalRelease::BUNDLE}"],
      'com.apple.security.application-groups' => [JournalRelease::SHARE_GROUP],
    }
    entitlements_path = File.join(dir, 'Journal.entitlements')
    File.write(entitlements_path, Plist::Emit.dump(entitlements))
    intermediate = wwdr_g3!(dir)

    prior = keychains
    private_security!('Create temporary keychain', 'create-keychain', '-p', keychain_password, keychain)
    keychain_created = true
    private_security!('Unlock temporary keychain', 'unlock-keychain', '-p', keychain_password, keychain)
    security!('set-keychain-settings', keychain)
    begin
      File.binwrite(p12_path, Base64.strict_decode64(p12_b64.gsub(/\s+/, '')))
      private_security!('Import Apple Distribution identity', 'import', p12_path, '-f', 'pkcs12',
                        '-k', keychain, '-P', p12_password, '-T', '/usr/bin/codesign')
    ensure
      FileUtils.rm_f(p12_path)
    end
    private_security!('Authorize Apple signing tools in the temporary keychain', 'set-key-partition-list',
                      '-S', 'apple-tool:,apple:', '-s', '-k', keychain_password, keychain)
    intermediate_sha1 = Digest::SHA1.file(intermediate).hexdigest.upcase
    unless security!('find-certificate', '-a', '-Z', keychain).include?(intermediate_sha1)
      security!('import', intermediate, '-k', keychain)
    end
    security!('list-keychains', '-d', 'user', '-s', keychain, *prior)

    available = security!('find-identity', '-v', '-p', 'codesigning', keychain)
                  .scan(/([0-9A-F]{40}) "Apple Distribution:/).flatten
    raise JournalRelease::Failure, 'No valid Apple Distribution identity exists in the imported certificate' if available.empty?
    profile_content, profile = select_profile!(fetch_profile_contents!(JournalRelease::BUNDLE),
                                               certificate_sha1s: available, identifier: JournalRelease::BUNDLE, directory: dir)
    share_content, share_profile = select_profile!(fetch_profile_contents!(JournalRelease::SHARE_BUNDLE),
                                                   certificate_sha1s: available, identifier: JournalRelease::SHARE_BUNDLE, directory: dir)
    File.binwrite(profile_path, profile_content)
    File.binwrite(share_profile_path, share_content)
    uuid = profile.fetch('UUID')
    raise JournalRelease::Failure, 'Expected an iOS App Store provisioning profile' unless JournalRelease.apple_uuid?(uuid) && Array(profile['Platform']).include?('iOS')
    share_uuid = share_profile.fetch('UUID')
    raise JournalRelease::Failure, 'Expected an iOS Share Extension profile' unless JournalRelease.apple_uuid?(share_uuid) && Array(share_profile['Platform']).include?('iOS')
    matching = available & profile_certificate_sha1s(profile)
    raise JournalRelease::Failure, 'Expected one valid Apple Distribution identity matching the Journal profile' unless matching.one?
    fingerprint = matching.first
    JournalRelease.validate_profile!(profile, entitlements, fingerprint)
    probe = File.join(dir, 'signing-probe')
    FileUtils.cp('/usr/bin/true', probe)
    sign_probe = ['/usr/bin/codesign', '--force', '--sign', fingerprint, probe]
    begin
      JournalRelease.run!(*sign_probe)
    rescue JournalRelease::Failure => error
      raise unless error.message.downcase.include?('unable to build chain') && File.file?(LOGIN_KEYCHAIN)
      unless security!('find-certificate', '-a', '-Z', LOGIN_KEYCHAIN).include?(intermediate_sha1)
        login_intermediate_was_missing = true
        security!('import', intermediate, '-k', LOGIN_KEYCHAIN)
      end
      JournalRelease.run!(*sign_probe)
    end
    JournalRelease.run!('/usr/bin/codesign', '--verify', '--strict', probe)

    JournalRelease.validate_profile!(share_profile, share_profile.fetch('Entitlements'), fingerprint,
                                     bundle: JournalRelease::SHARE_BUNDLE)
    {profile_path => uuid, share_profile_path => share_uuid}.each do |source, profile_uuid|
      destination = File.join(XCODE_PROFILES, "#{profile_uuid}.mobileprovision")
      begin
        install_profile!(source, destination)
        installed_profiles[destination] = source
      rescue Errno::EEXIST
        raise JournalRelease::Failure, 'Xcode already has a different profile with the same UUID' unless FileUtils.compare_file(source, destination)
      end
    end

    puts 'Journal TestFlight profile and Apple Distribution identity verified.'
    $stdout.flush
    run_command({
      'EXISTING_APPSTORE_PROFILE' => profile_path,
      'EXISTING_SHARE_APPSTORE_PROFILE' => share_profile_path,
      'EXISTING_CERTIFICATE_SHA1' => fingerprint,
      'JOURNAL_IOS_SIGN_ENTITLEMENTS' => entitlements_path,
      'JOURNAL_IOS_APPSTORE_PROFILE_BASE64' => nil,
      'JOURNAL_IOS_SHARE_APPSTORE_PROFILE_BASE64' => nil,
      'JOURNAL_IOS_DISTRIBUTION_P12_BASE64' => nil,
      'JOURNAL_IOS_DISTRIBUTION_P12_PASSWORD' => nil,
    }, command)
  ensure
    begin
      [p12_b64, p12_password, keychain_password].each { |value| JournalRelease.wipe(value) if value }
      installed_profiles.each do |destination, source|
        File.unlink(destination) if File.file?(destination) && FileUtils.compare_file(source, destination)
      end
    ensure
      begin
        if login_intermediate_was_missing && security!('find-certificate', '-a', '-Z', LOGIN_KEYCHAIN).include?(intermediate_sha1)
          security!('delete-certificate', '-Z', intermediate_sha1, LOGIN_KEYCHAIN)
        end
      ensure
        if keychain_created
          # Deleting this keychain also removes its entry from the search list.
          security!('delete-keychain', keychain)
        end
      end
    end
  end

  def self.keychains
    Shellwords.split(security!('list-keychains', '-d', 'user'))
  end

  def self.run_command(environment, command)
    pid = Process.spawn(environment, *command, pgroup: true)
    handlers = %w[INT TERM].to_h do |signal|
      [signal, Signal.trap(signal) { Process.kill(signal, -pid) rescue nil }]
    end
    _, status = Process.wait2(pid)
    status.exitstatus || 128 + status.termsig
  ensure
    handlers&.each { |signal, handler| Signal.trap(signal, handler) }
  end
end

if __FILE__ == $PROGRAM_NAME
  if ARGV.empty? || %w[-h --help].include?(ARGV.first)
    puts 'Usage: bundle exec ruby fastlane/with_testflight_signing.rb -- COMMAND [ARG ...]'
    exit(ARGV.empty? ? 1 : 0)
  end
  unless ARGV.shift == '--' && !ARGV.empty?
    abort 'Pass a command after --. Use --help for usage.'
  end

  Signal.trap('TERM') { raise Interrupt }
  begin
    exit JournalTestFlightSigning.run(ARGV)
  rescue Interrupt
    exit 130
  rescue JournalRelease::Failure, ArgumentError, KeyError, SystemCallError => error
    abort "TestFlight signing preparation: #{error.message}"
  end
end

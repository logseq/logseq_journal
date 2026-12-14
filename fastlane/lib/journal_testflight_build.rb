module JournalRelease
  def self.run_logged!(argv, log_path, env: {}, chdir: nil)
    FileUtils.mkdir_p(File.dirname(log_path))
    options = {out: log_path, err: log_path}
    options[:chdir] = chdir if chdir
    success = system(env, *argv.map(&:to_s), options)
    raise Failure, "#{File.basename(argv.first.to_s)} failed; full log: #{log_path}" unless success
    true
  end

  def self.profile_plist!(path)
    Plist.parse_xml(run!('/usr/bin/openssl', 'smime', '-inform', 'der', '-verify', '-noverify', '-in', path), marshal: false)
  end

  def self.profile_uuid!(path)
    profile_plist!(path).fetch('UUID')
  end

  def self.configure_signing!(prepared, profile:, share_profile:, identity:)
    require 'xcodeproj'
    project = Xcodeproj::Project.open(File.join(prepared, 'Journal.xcodeproj'))
    uuids = {
      'Journal' => profile_uuid!(profile),
      'JournalShare' => profile_uuid!(share_profile)
    }
    uuids.each do |target_name, uuid|
      target = project.targets.find { |candidate| candidate.name == target_name }
      raise Failure, "Missing #{target_name} target in prepared project" unless target
      target.build_configurations.each do |config|
        next unless config.name == 'Release'
        config.build_settings.merge!(
          'CODE_SIGNING_ALLOWED' => 'YES',
          'CODE_SIGNING_REQUIRED' => 'YES',
          'CODE_SIGN_IDENTITY' => identity.upcase,
          'CODE_SIGN_STYLE' => 'Manual',
          'DEVELOPMENT_TEAM' => TEAM,
          'PROVISIONING_PROFILE_SPECIFIER' => uuid
        )
      end
    end
    project.save
    true
  end

  def self.resolve_packages!(prepared, cache:, log:)
    run_logged!([
      '/usr/bin/xcodebuild', '-resolvePackageDependencies',
      '-project', File.join(prepared, 'Journal.xcodeproj'),
      '-scheme', 'Journal',
      '-packageCachePath', File.join(cache, 'PackageCache'),
      '-clonedSourcePackagesDirPath', File.join(cache, 'SourcePackages')
    ], log)
    verify_package_pins!(prepared)
  end

  def self.verify_package_pins!(prepared)
    resolved = File.join(prepared, 'Journal.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved')
    raise Failure, 'Swift package resolution did not write Package.resolved' unless File.file?(resolved)
    data = JSON.parse(File.read(resolved))
    swift_draw = data.fetch('pins').find { |pin| pin['identity'] == 'swiftdraw' }
    version = swift_draw && swift_draw.fetch('state')['version']
    raise Failure, 'SwiftDraw package pin is not 0.24.0' unless version == '0.24.0'
    true
  end

  def self.archive_signed!(prepared, archive:, cache:, log:)
    raise Failure, 'Archive already exists; preserve it' if File.exist?(archive)
    run_logged!([
      '/usr/bin/xcodebuild', 'archive',
      '-project', File.join(prepared, 'Journal.xcodeproj'),
      '-scheme', 'Journal',
      '-configuration', 'Release',
      '-derivedDataPath', File.join(cache, 'DerivedData'),
      '-clonedSourcePackagesDirPath', File.join(cache, 'SourcePackages'),
      '-packageCachePath', File.join(cache, 'PackageCache'),
      '-disableAutomaticPackageResolution',
      '-skipPackageUpdates',
      '-sdk', 'iphoneos',
      '-destination', 'generic/platform=iOS',
      '-archivePath', archive,
      '-jobs', '1'
    ], log)
  end

  def self.validate_archive!(prepared, archive:, signed: true)
    _prepared, inputs = prepared_inputs!(prepared)
    app = File.join(archive, 'Products/Applications/JournalApp.app')
    validate_info!(read_plist(File.join(app, 'Info.plist')), version: inputs.fetch('version'), build: inputs.fetch('build'), source_sha: inputs.fetch('source_sha'), experimental: true)
    share = share_extension!(app, version: inputs.fetch('version'), build: inputs.fetch('build'))
    executable = File.join(app, 'JournalApp')
    symbols = File.join(archive, 'dSYMs/JournalApp.app.dSYM')
    ids = lambda do |path|
      run!('/usr/bin/xcrun', 'dwarfdump', '--uuid', path).scan(/UUID: ([0-9A-F-]+) \(([^)]+)\)/).sort
    end
    raise Failure, 'Archive dSYM UUID mismatch' unless !ids.call(executable).empty? && ids.call(executable) == ids.call(symbols)
    if signed
      run!('/usr/bin/codesign', '--verify', '--deep', '--strict', app)
      Dir.mktmpdir('journal-archive-signing-') do |directory|
        verify_signed_bundle!(app, bundle_id: BUNDLE, executable_name: 'JournalApp', certificate_directory: directory)
        verify_signed_bundle!(share, bundle_id: SHARE_BUNDLE, executable_name: 'JournalShare', certificate_directory: directory)
      end
    end
    inputs
  end

  def self.write_export_options!(path, profile:, share_profile:, identity:)
    hash = {
      'method' => 'app-store',
      'destination' => 'export',
      'signingStyle' => 'manual',
      'teamID' => TEAM,
      'signingCertificate' => identity.upcase,
      'provisioningProfiles' => {
        BUNDLE => profile_uuid!(profile),
        SHARE_BUNDLE => profile_uuid!(share_profile)
      },
      'manageAppVersionAndBuildNumber' => false,
      'uploadSymbols' => true
    }
    File.write(path, Plist::Emit.dump(hash), perm: 0o600)
    path
  end

  def self.export_archive!(archive:, output:, export_options:, log:)
    raise Failure, 'Export directory already exists; preserve it' if File.exist?(output)
    fastlane_dir = Gem::Specification.find_by_name('fastlane').gem_dir
    wrapper = File.join(fastlane_dir, 'gym/lib/assets/wrap_xcodebuild/xcbuild-safe.sh')
    raise Failure, 'fastlane xcbuild-safe wrapper is unavailable' unless File.executable?(wrapper)
    original_path = ENV['PATH']
    begin
      ENV['PATH'] = '/usr/bin:/bin:/usr/sbin:/sbin'
      run_logged!([
        '/usr/bin/xcrun', wrapper,
        '-exportArchive', '-archivePath', archive,
        '-exportPath', output,
        '-exportOptionsPlist', export_options
      ], log)
    ensure
      ENV['PATH'] = original_path
    end
    exported = File.join(output, 'Journal.ipa')
    archive_named = File.join(output, 'Logseq Journal.ipa')
    File.rename(archive_named, exported) if File.file?(archive_named) && !File.exist?(exported)
    raise Failure, 'Export did not produce Journal.ipa' unless File.file?(exported)
    exported
  end

  def self.verify_export!(prepared, ipa:, output:, version:, build:, source_sha:)
    prepared_inputs!(prepared)
    sha256 = Digest::SHA256.file(ipa).hexdigest
    report = verify_ipa!(ipa: ipa, version: version, build: build, sha256: sha256, source_sha: source_sha, experimental: true)
    verification = File.join(output, 'verification.json')
    unless File.file?(verification) && JSON.parse(File.read(verification)) == report
      File.write(verification, JSON.pretty_generate(report) + "\n", perm: 0o600)
    end
    report
  end
end

require 'zip'

module JournalRelease
  def self.read_plist(path)
    Plist.parse_xml(run!('/usr/bin/plutil','-convert','xml1','-o','-',path),marshal: false)
  end

  def self.share_extension!(app, version:, build:)
    share=File.join(app,'PlugIns','JournalShare.appex')
    info=read_plist(File.join(share,'Info.plist'))
    valid=info.values_at('CFBundleIdentifier','CFBundleExecutable','CFBundleShortVersionString',
      'CFBundleVersion','CFBundlePackageType','UIDeviceFamily')==[SHARE_BUNDLE,'JournalShare',version,build,'XPC!',[1]] &&
      info.dig('NSExtension','NSExtensionPointIdentifier')=='com.apple.share-services'
    raise Failure, 'Invalid Journal Share Extension bundle' unless valid
    share
  end

  def self.verify_signed_bundle!(bundle_path, bundle_id:, executable_name:, certificate_directory:)
    ent_xml=run!('/usr/bin/codesign','-d','--entitlements',':-',bundle_path)
    ent=Plist.parse_xml(ent_xml,marshal: false)
    profile=Plist.parse_xml(run!('/usr/bin/openssl','smime','-inform','der','-verify','-noverify',
      '-in',File.join(bundle_path,'embedded.mobileprovision')),marshal: false)
    prefix=File.join(certificate_directory,bundle_id+'.certificate')
    run!('/usr/bin/codesign','-d',"--extract-certificates=#{prefix}",bundle_path)
    cert_sha=Digest::SHA1.file(prefix+'0').hexdigest
    validate_profile!(profile,ent,cert_sha,bundle: bundle_id)
    executable=File.join(bundle_path,executable_name)
    raise Failure, 'IPA must contain arm64 only' unless run!('/usr/bin/lipo','-archs',executable).strip=='arm64'
    load_commands=run!('/usr/bin/otool','-l',executable)
    raise Failure, 'Executable is not an iPhoneOS image' unless load_commands.match?(/cmd LC_BUILD_VERSION\s+cmdsize \d+\s+platform (?:2|IOS)\b/)
    profile
  end

  def self.verify_ipa!(ipa:, version:, build:, sha256:, source_sha:, experimental: false)
    raise Failure, 'IPA SHA256 mismatch' unless sha256.to_s.match?(/\A[0-9a-f]{64}\z/) && Digest::SHA256.file(ipa).hexdigest==sha256
    Dir.mktmpdir('journal-ipa-') do |directory|
      Zip::File.open(ipa) do |zip|
        zip.each do |entry|
          destination=File.expand_path(entry.name,directory)
          raise Failure, 'Unsafe IPA entry' unless destination.start_with?(directory+'/') && !entry.symlink?
          FileUtils.mkdir_p(File.dirname(destination))
          entry.extract(entry.name,destination_directory: directory)
        end
      end
      apps=Dir[File.join(directory,'Payload','*.app')]
      raise Failure, 'IPA must contain exactly one Journal app' unless apps.length==1
      app=apps.first; info=read_plist(File.join(app,'Info.plist'))
      validate_info!(info,version: version,build: build,source_sha: source_sha,experimental: experimental)
      share=share_extension!(app,version: version,build: build)
      run!('/usr/bin/codesign','--verify','--deep','--strict',app)
      profile=verify_signed_bundle!(app,bundle_id: BUNDLE,executable_name: info.fetch('CFBundleExecutable'),certificate_directory: directory)
      verify_signed_bundle!(share,bundle_id: SHARE_BUNDLE,executable_name: 'JournalShare',certificate_directory: directory)
      {'app_id'=>APP_ID,'bundle_id'=>BUNDLE,'team_id'=>TEAM,'version'=>version,'build'=>build,
       'ipa_sha256'=>sha256,'source_sha'=>info.fetch('JournalSourceRevision'),
       'profile_uuid'=>profile.fetch('UUID'),'cross_abi_validated'=>false,
       'build_mode'=>info.fetch('JournalBuildMode')}
    end
  end
end

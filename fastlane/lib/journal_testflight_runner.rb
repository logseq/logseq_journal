require_relative 'journal_release'

module JournalRelease
  class TestFlightRunner
    STEPS = [
      ['device_receipt', :device_receipt_complete?, :build_device_receipt!],
      ['prepare', :prepare_complete?, :prepare_project!],
      ['packages', :packages_complete?, :resolve_project_packages!],
      ['archive', :archive_complete?, :archive_project!],
      ['export', :export_complete?, :export_project!],
      ['publish', :publish_complete?, :publish_project!]
    ].freeze

    attr_reader :root, :work_root, :state_dir, :native_cache, :archive_cache, :wait_timeout

    def initialize(root:, work_root:, state_dir:, wait_timeout: 3600)
      @root = File.expand_path(root)
      @work_root = JournalRelease.external!(work_root, root: @root)
      @state_dir = JournalRelease.external!(state_dir, root: @root)
      @native_cache = File.join(@work_root, 'native-cache')
      @archive_cache = File.join(@work_root, 'archive-cache')
      @wait_timeout = wait_timeout.to_i
      raise Failure, 'wait_timeout must be a positive number of seconds' unless @wait_timeout.positive?
    end

    def run!
      FileUtils.mkdir_p(work_root, mode: 0o700)
      File.open(File.join(work_root, 'runner.lock'), File::RDWR | File::CREAT, 0o600) do |lock|
        raise Failure, 'Another Journal TestFlight release command is running' unless lock.flock(File::LOCK_EX | File::LOCK_NB)
        if recovery_candidate?
          metadata = validate_metadata!(JSON.parse(File.read(metadata_path)))
          execute(metadata)
          return current_dir
        end
        preflight_checkout!
        metadata = load_or_start_attempt
        if publish_complete?(metadata)
          puts "already published #{metadata.fetch('version')} (#{metadata.fetch('build')}); output: #{current_dir}"
          return current_dir
        end
        execute(metadata)
      end
    end

    def recovery_candidate?
      return false unless File.file?(metadata_path)
      metadata = JSON.parse(File.read(metadata_path))
      return false unless metadata['version'].is_a?(String) && metadata['build'].is_a?(String)
      ledger_records(metadata).any? && !publish_complete?(metadata)
    rescue Failure, SystemCallError, JSON::ParserError, KeyError
      false
    end

    private

    def execute(metadata)
      steps = ledger_records(metadata).any? ? STEPS.select { |name, _complete, _action| name == 'publish' } : STEPS
      steps.each do |name, complete, action|
        if step_complete?(name, complete, metadata)
          puts "reusing validated #{name}"
        else
          puts "==> #{name}"
          send(action, metadata)
          raise Failure, "#{name} did not produce its verified output" unless step_complete?(name, complete, metadata)
        end
        $stdout.flush
      end
      puts "published #{metadata.fetch('version')} (#{metadata.fetch('build')}); output: #{current_dir}"
      current_dir
    end

    def step_complete?(name, complete, metadata)
      send(complete, metadata)
    rescue Failure, SystemCallError, JSON::ParserError, KeyError
      raise if name == 'publish' || ledger_records(metadata).any?
      paths = step_artifacts(name).select { |path| File.exist?(path) }
      raise if paths.empty?
      quarantine_invalid!(name, paths)
      false
    end

    def step_artifacts(name)
      case name
      when 'device_receipt' then [receipt_path]
      when 'prepare' then [prepared_path]
      when 'packages' then [File.join(prepared_path, 'Journal.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved')]
      when 'archive' then [archive_path]
      when 'export' then [export_path]
      else []
      end
    end

    def quarantine_invalid!(name, paths)
      directory = File.join(current_dir, 'invalid')
      FileUtils.mkdir_p(directory, mode: 0o700)
      stamp = Time.now.utc.strftime('%Y%m%dT%H%M%SZ')
      paths.each_with_index do |path, index|
        destination = File.join(directory, "#{stamp}-#{name}-#{index}-#{File.basename(path)}")
        File.rename(path, destination)
      end
      puts "quarantined invalid #{name} artifact under #{directory}"
    end

    def current_dir
      File.join(work_root, 'current')
    end

    def metadata_path
      File.join(current_dir, 'release.json')
    end

    def preflight_checkout!
      raise Failure, "#{root} is not a Git checkout" unless File.exist?(File.join(root, '.git'))
      @source_sha = JournalRelease.run!('git', '-C', root, 'rev-parse', 'HEAD').strip
      status = JournalRelease.run!('git', '-C', root, 'status', '--porcelain', '--untracked-files=all')
      raise Failure, 'MAIN_WORKTREE is not clean' unless status.empty?
      remote = JournalRelease.run!('git', '-C', root, 'ls-remote', 'origin', 'refs/heads/main').split.first
      raise Failure, 'could not resolve origin refs/heads/main' if remote.to_s.empty?
      raise Failure, "MAIN_WORKTREE is not current main (#{remote})" unless remote == @source_sha
      @version = JournalRelease.read_plist(File.join(root, 'apple/Info.plist')).fetch('CFBundleShortVersionString')
      @lui_package = default_lui_package
    end

    def default_lui_package
      candidates = Dir[File.join(root, '.ci-deps/lui-*/platform/apple')].select { |path| File.directory?(path) }
      raise Failure, 'Expected exactly one .ci-deps/lui-*/platform/apple package; set up the locked LUI dependency' unless candidates.one?
      candidates.first
    end

    def load_or_start_attempt
      if File.file?(metadata_path)
        metadata = JSON.parse(File.read(metadata_path))
        records = ledger_records(metadata)
        if publish_complete?(metadata)
          return metadata if metadata['source_sha'] == @source_sha
          rotate_attempt!('completed', metadata)
          return start_attempt!
        end
        if records.empty? && metadata['source_sha'] != @source_sha
          rotate_attempt!('abandoned', metadata)
          return start_attempt!
        end
        if records.empty?
          fresh = JournalRelease.next_testflight_build_number!
          unless fresh[8, 4] == metadata.fetch('build')[8, 4]
            rotate_attempt!('abandoned', metadata)
            return start_attempt!(build: fresh)
          end
        end
        validate_metadata!(metadata)
        metadata
      else
        if File.directory?(current_dir) && !Dir.empty?(current_dir)
          rotate_attempt!('orphaned', {'version' => 'unknown', 'build' => 'unknown', 'source_sha' => 'unknown'})
        end
        start_attempt!
      end
    end

    def validate_metadata!(metadata)
      required = %w[schema_version version build source_sha lui_package created_utc]
      raise Failure, 'Release metadata is incomplete' unless required.all? { |key| metadata[key].is_a?(String) && !metadata[key].empty? }
      upload_started = ledger_records(metadata).any?
      raise Failure, 'Release metadata belongs to a different source revision' unless upload_started || metadata.fetch('source_sha') == @source_sha
      raise Failure, 'Release metadata belongs to a different LUI package' unless upload_started || metadata.fetch('lui_package') == @lui_package
      metadata
    end

    def start_attempt!(build: nil)
      build ||= JournalRelease.next_testflight_build_number!
      raise Failure, "invalid generated build number: #{build}" unless build.match?(/\A\d{12}\z/)
      FileUtils.mkdir_p(current_dir, mode: 0o700)
      metadata = {
        'schema_version' => '1',
        'status' => 'active',
        'version' => @version,
        'build' => build,
        'source_sha' => @source_sha,
        'lui_package' => @lui_package,
        'created_utc' => Time.now.utc.iso8601
      }
      write_metadata!(metadata)
      puts "version=#{metadata.fetch('version')} build=#{build} source=#{metadata.fetch('source_sha')}"
      metadata
    end

    def write_metadata!(metadata)
      Tempfile.create('.release-', current_dir) do |file|
        file.write(JSON.pretty_generate(metadata) + "\n")
        file.flush
        file.fsync
        File.rename(file.path, metadata_path)
      end
    end

    def rotate_attempt!(kind, metadata)
      return unless File.exist?(current_dir)
      destination_root = File.join(work_root, kind)
      FileUtils.mkdir_p(destination_root, mode: 0o700)
      stamp = Time.now.utc.strftime('%Y%m%dT%H%M%SZ')
      base = "#{stamp}-#{metadata['version']}-#{metadata['build']}-#{metadata['source_sha'].to_s[0, 12]}"
      destination = File.join(destination_root, base)
      suffix = 1
      while File.exist?(destination)
        suffix += 1
        destination = "#{base}-#{suffix}"
      end
      File.rename(current_dir, destination)
      inputs_path = File.join(destination, 'prepared/release-inputs.json')
      if File.file?(inputs_path)
        begin
          inputs = JSON.parse(File.read(inputs_path))
          manifest_path = inputs['manifest_path'].to_s
          if manifest_path.start_with?(current_dir + '/')
            inputs['manifest_path'] = destination + manifest_path.delete_prefix(current_dir)
            File.write(inputs_path, JSON.pretty_generate(inputs) + "\n", perm: 0o600)
          end
        rescue SystemCallError, JSON::ParserError, TypeError => error
          warn "preserved unreadable rotated release inputs: #{error.message}"
        end
      end
      destination
    end

    def ledger_records(metadata)
      key = Digest::SHA256.hexdigest([APP_ID, metadata.fetch('version'), metadata.fetch('build')].join('/'))
      Dir[File.join(state_dir, "#{key}-*.json")].sort.map do |path|
        JSON.parse(File.read(path))
      end
    end

    def accepted_record?(record)
      record['upload_accepted'] || record['apple_build_id'] ||
        (record['apple_upload_id'] && record['upload_state'] != 'FAILED') ||
        %w[tool_reported_success published_to_logseq_team].include?(record['status']) ||
        JournalRelease.transport_success?(record.dig('transport', 'exit_code'), record.dig('transport', 'output').to_s)
    end

    def receipt_path
      File.join(current_dir, 'device-receipt.manifest.json')
    end

    def prepared_path
      File.join(current_dir, 'prepared')
    end

    def archive_path
      File.join(current_dir, 'Journal.xcarchive')
    end

    def export_path
      File.join(current_dir, 'export')
    end

    def ipa_path
      File.join(export_path, 'Journal.ipa')
    end

    def signing_environment!
      names = %w[EXISTING_APPSTORE_PROFILE EXISTING_SHARE_APPSTORE_PROFILE EXISTING_CERTIFICATE_SHA1 JOURNAL_IOS_SIGN_ENTITLEMENTS]
      missing = names.reject { |name| ENV[name].to_s != '' }
      raise Failure, "missing signing environment: #{missing.join(', ')}" unless missing.empty?
      {
        profile: ENV.fetch('EXISTING_APPSTORE_PROFILE'),
        share_profile: ENV.fetch('EXISTING_SHARE_APPSTORE_PROFILE'),
        identity: ENV.fetch('EXISTING_CERTIFICATE_SHA1'),
        entitlements: ENV.fetch('JOURNAL_IOS_SIGN_ENTITLEMENTS')
      }
    end

    def run_builder!(arguments, stdout_log, stderr_log)
      FileUtils.mkdir_p(File.dirname(stdout_log))
      env = {
        'LC_ALL' => 'en_US.ISO8859-1',
        'PYTHONUTF8' => '0',
        'PKG_CONFIG_PATH' => nil
      }
      command = ['bash', '.agents/skills/journal-build/scripts/build_journal_apple.sh', *arguments]
      success = system(env, *command, chdir: root, out: stdout_log, err: stderr_log)
      raise Failure, "journal build failed; full logs: #{stdout_log}, #{stderr_log}" unless success
    end

    def device_receipt_complete?(metadata)
      return false unless File.file?(receipt_path)
      manifest = JournalRelease.verify_inputs!(root: root, manifest_path: receipt_path, lui: metadata.fetch('lui_package'), experimental: true)
      manifest.fetch('source_sha') == metadata.fetch('source_sha')
    end

    def stable_signing_input!(source, extension)
      digest = Digest::SHA256.file(source).hexdigest
      directory = File.join(work_root, 'signing-inputs')
      FileUtils.mkdir_p(directory, mode: 0o700)
      destination = File.join(directory, "#{digest}#{extension}")
      unless File.file?(destination) && Digest::SHA256.file(destination).hexdigest == digest
        FileUtils.cp(source, destination)
        File.chmod(0o600, destination)
      end
      destination
    end

    def build_device_receipt!(metadata)
      signing = signing_environment!
      signing = {
        identity: signing.fetch(:identity),
        profile: stable_signing_input!(signing.fetch(:profile), '.mobileprovision'),
        share_profile: stable_signing_input!(signing.fetch(:share_profile), '.share.mobileprovision'),
        entitlements: stable_signing_input!(signing.fetch(:entitlements), '.entitlements')
      }
      producer_stdout = File.join(current_dir, 'producer.stdout.log')
      producer_stderr = File.join(current_dir, 'producer.stderr.log')
      run_builder!([
        'macos', '--producer-only', '--switch', root,
        '--lui-package', metadata.fetch('lui_package'),
        '--cache-dir', native_cache,
        '--configuration', 'release', '--jobs', '4'
      ], producer_stdout, producer_stderr)
      native_input = File.read(producer_stdout).lines.map(&:strip).reject(&:empty?).last
      raise Failure, 'producer did not return a native input envelope' unless native_input && File.file?(native_input)
      device_stdout = File.join(current_dir, 'device.stdout.log')
      device_stderr = File.join(current_dir, 'device.stderr.log')
      run_builder!([
        'ios-device', '--experimental-host-restamp', '--native-manifest', native_input,
        '--lui-package', metadata.fetch('lui_package'), '--cache-dir', native_cache,
        '--configuration', 'release', '--jobs', '4',
        '--sign-identity', signing.fetch(:identity),
        '--provisioning-profile', signing.fetch(:profile),
        '--share-provisioning-profile', signing.fetch(:share_profile),
        '--sign-entitlements', signing.fetch(:entitlements)
      ], device_stdout, device_stderr)
      produced = File.read(device_stderr)[/^manifest: (.+)$/, 1]
      raise Failure, 'device build did not return a receipt' unless produced && File.file?(produced)
      FileUtils.cp(produced, receipt_path)
    end

    def prepare_complete?(metadata)
      return false unless File.directory?(prepared_path)
      _prepared, inputs = JournalRelease.prepared_inputs!(prepared_path)
      inputs.values_at('version', 'build', 'source_sha') == metadata.values_at('version', 'build', 'source_sha')
    end

    def prepare_project!(metadata)
      raise Failure, 'Prepared output already exists but is invalid; preserve it for inspection' if File.exist?(prepared_path)
      JournalRelease.prepare!(root: root, manifest_path: receipt_path, lui: metadata.fetch('lui_package'), output: prepared_path, version: metadata.fetch('version'), build: metadata.fetch('build'), experimental: true)
    end

    def packages_complete?(_metadata)
      File.file?(File.join(prepared_path, 'Journal.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved')) &&
        JournalRelease.verify_package_pins!(prepared_path)
    end

    def resolve_project_packages!(_metadata)
      signing_environment!
      JournalRelease.configure_signing!(prepared_path, **signing_environment!.slice(:profile, :share_profile, :identity))
      JournalRelease.resolve_packages!(prepared_path, cache: archive_cache, log: File.join(current_dir, 'resolve-packages.log'))
    end

    def archive_complete?(_metadata)
      return false unless File.directory?(archive_path)
      JournalRelease.validate_archive!(prepared_path, archive: archive_path, signed: true)
      true
    end

    def archive_project!(_metadata)
      raise Failure, 'Archive already exists but is invalid; preserve it for inspection' if File.exist?(archive_path)
      JournalRelease.configure_signing!(prepared_path, **signing_environment!.slice(:profile, :share_profile, :identity))
      JournalRelease.archive_signed!(prepared_path, archive: archive_path, cache: archive_cache, log: File.join(current_dir, 'archive.log'))
    end

    def export_complete?(metadata)
      return false unless File.exist?(export_path)
      raise Failure, 'Export directory is incomplete' unless File.file?(ipa_path)
      JournalRelease.verify_export!(prepared_path, ipa: ipa_path, output: export_path, version: metadata.fetch('version'), build: metadata.fetch('build'), source_sha: metadata.fetch('source_sha'))
      true
    end

    def export_project!(_metadata)
      raise Failure, 'Export directory already exists but is invalid; preserve it for inspection' if File.exist?(export_path)
      signing = signing_environment!
      options = File.join(current_dir, 'export-options.plist')
      JournalRelease.write_export_options!(options, profile: signing.fetch(:profile), share_profile: signing.fetch(:share_profile), identity: signing.fetch(:identity))
      JournalRelease.export_archive!(archive: archive_path, output: export_path, export_options: options, log: File.join(current_dir, 'export.log'))
    end

    def publish_complete?(metadata)
      summary = File.join(current_dir, 'release-summary.json')
      return false unless File.file?(summary)
      data = JSON.parse(File.read(summary))
      data['status'] == 'published_to_logseq_team' && data['build'] == metadata.fetch('build')
    end

    def publish_project!(metadata)
      records = ledger_records(metadata)
      report = nil
      unless records.any?
        report = JournalRelease.verify_export!(prepared_path, ipa: ipa_path, output: export_path, version: metadata.fetch('version'), build: metadata.fetch('build'), source_sha: metadata.fetch('source_sha'))
        ipa_sha256 = Digest::SHA256.file(ipa_path).hexdigest
        raise Failure, 'IPA changed after verification' unless ipa_sha256 == report.fetch('ipa_sha256')
      end
      result = nil
      if (accepted = records.find { |record| accepted_record?(record) })
        apple_id = accepted['apple_upload_id'] || accepted['apple_build_id'] || accepted.dig('distribution', 'build_id') || visible_apple_receipt(metadata)
        unless apple_id
          raise Failure, 'A previous accepted upload has no visible Apple receipt; inspect App Store Connect before retrying'
        end
        result = JournalRelease.inspect_testflight!(version: metadata.fetch('version'), build: metadata.fetch('build'), apple_id: apple_id, state_dir: state_dir, wait_timeout: wait_timeout)
      elsif records.any?
        apple_id = visible_apple_receipt(metadata)
        unless apple_id
          raise Failure, 'A previous publish attempt is uncertain and Apple has no visible receipt; inspect App Store Connect before retrying'
        end
        result = JournalRelease.inspect_testflight!(version: metadata.fetch('version'), build: metadata.fetch('build'), apple_id: apple_id, state_dir: state_dir, wait_timeout: wait_timeout)
      else
        pre_publish_freshness!(metadata)
        result = JournalRelease.publish!(package: report, ipa: ipa_path, state_dir: state_dir, wait_timeout: wait_timeout)
      end
      unless result['status'] == 'published_to_logseq_team'
        raise Failure, "TestFlight publish stopped at #{result['status']}. Rerun the same command after Apple processing changes."
      end
      metadata['status'] = 'published_to_logseq_team'
      write_metadata!(metadata)
      summary = (report || {'version' => metadata.fetch('version'), 'build' => metadata.fetch('build'), 'source_sha' => metadata.fetch('source_sha')}).merge(
        'status' => result.fetch('status'), 'apple_upload_id' => result['apple_upload_id'], 'apple_build_id' => result['apple_build_id']
      ).compact
      summary['ipa_sha256'] ||= Digest::SHA256.file(ipa_path).hexdigest if File.file?(ipa_path)
      File.write(File.join(current_dir, 'release-summary.json'), JSON.pretty_generate(summary) + "\n", perm: 0o600)
      true
    end

    def pre_publish_freshness!(metadata)
      fresh = JournalRelease.next_testflight_build_number!
      raise Failure, "TestFlight sequence advanced during build (#{metadata.fetch('build')[8, 4]} != #{fresh[8, 4]}). Rerun the same command to start a fresh attempt." unless fresh[8, 4] == metadata.fetch('build')[8, 4]
      remote = JournalRelease.run!('git', '-C', root, 'ls-remote', 'origin', 'refs/heads/main').split.first
      raise Failure, 'origin/main advanced during build; rerun the same command to release current main' unless remote == metadata.fetch('source_sha')
    end

    def visible_apple_receipt(metadata)
      package = {'app_id' => APP_ID, 'version' => metadata.fetch('version'), 'build' => metadata.fetch('build')}
      api_key = JournalRelease.asc_api_key!
      JournalRelease.with_release_environment(api_key) do
        app = JournalRelease.asc_app!(api_key)
        scope = {app_id: app.id, version: package.fetch('version'), build: package.fetch('build')}
        uploads = JournalRelease.testflight_uploads(**scope).reject { |upload| JournalRelease.build_upload_state(upload) == 'FAILED' }
        builds = JournalRelease.release_builds(**scope)
        raise Failure, 'Multiple Apple uploads match this exact build; inspect App Store Connect before retrying' if uploads.length > 1
        raise Failure, 'Multiple Apple builds match this exact build; inspect App Store Connect before retrying' if builds.length > 1
        return uploads.first.id if uploads.one?
        builds.first&.id
      end
    end
  end
end

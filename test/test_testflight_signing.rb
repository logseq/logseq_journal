require_relative '../fastlane/with_testflight_signing'

Dir.mktmpdir('journal-testflight-signing-') do |directory|
  intermediate = JournalTestFlightSigning.wwdr_g3!(directory)
  certificate = OpenSSL::X509::Certificate.new(File.binread(intermediate))
  subject = certificate.subject.to_a
  raise 'Expected the Apple WWDR G3 intermediate' unless
    subject.assoc('CN')&.at(1) == 'Apple Worldwide Developer Relations Certification Authority' &&
    subject.assoc('OU')&.at(1) == 'G3'

  developer = File.join(directory, 'Other Xcode.app', 'Contents', 'Developer')
  FileUtils.mkdir_p(developer)
  previous = ENV['DEVELOPER_DIR']
  begin
    ENV['DEVELOPER_DIR'] = developer
    JournalTestFlightSigning.wwdr_g3!(directory)
    raise 'Accepted an Xcode installation without WWDR G3'
  rescue JournalRelease::Failure => error
    raise unless error.message.include?('WWDR G3')
  ensure
    ENV['DEVELOPER_DIR'] = previous
  end
end

puts 'TestFlight signing certificate checks passed'

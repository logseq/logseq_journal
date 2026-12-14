#!/usr/bin/env ruby
require 'optparse'
require_relative 'lib/journal_release'
require_relative 'lib/journal_testflight_runner'

options = {
  root: ENV['MAIN_WORKTREE'] || JournalRelease::ROOT,
  work_root: ENV['RELEASE_WORK_ROOT'] || File.expand_path('~/Library/Caches/com.logseq.journal/testflight-release'),
  state_dir: ENV['RELEASE_STATE'] || File.expand_path('~/Library/Caches/com.logseq.journal/testflight-state'),
  wait_timeout: (ENV['WAIT_TIMEOUT'] || 3600).to_i
}

parser = OptionParser.new do |opts|
  opts.banner = <<~USAGE
    Usage: fastlane/testflight_release.rb [options]

    Publish the clean current origin/main checkout to TestFlight. Required secrets
    are the JOURNAL_ASC_* API key and JOURNAL_IOS_DISTRIBUTION_P12_* variables
    documented in docs/ios-release.md. The command fetches active App Store
    provisioning profiles and never reads signing material from lane arguments.
  USAGE
  opts.on('--root PATH', 'Clean checkout of the intended origin/main revision') { |value| options[:root] = value }
  opts.on('--work-root PATH', 'Reusable release work root outside every checkout') { |value| options[:work_root] = value }
  opts.on('--state-dir PATH', 'Durable TestFlight attempt state directory') { |value| options[:state_dir] = value }
  opts.on('--wait-timeout SECONDS', Integer, 'Apple processing wait timeout') { |value| options[:wait_timeout] = value }
  opts.on('-h', '--help', 'Show usage') do
    puts opts
    exit 0
  end
end

begin
  parser.parse!(ARGV)
  raise OptionParser::InvalidArgument, 'unexpected positional arguments' unless ARGV.empty?
  JournalRelease::TestFlightRunner.new(**options).run!
rescue OptionParser::ParseError, JournalRelease::Failure, ArgumentError, KeyError, SystemCallError => error
  abort "testflight_release: #{JournalRelease.redact(error.message)}"
end

#!/usr/bin/env ruby
# frozen_string_literal: true

require "net/http"
require "optparse"
require "uri"

module DaloFormulaUpdater
  VERSION_PATTERN = /\A(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?\z/.freeze
  TAG_PATTERN = /\A(?:dalo-)?v(\d+\.\d+\.\d+(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?)\z/.freeze
  EXPLICIT_VERSION_PATTERN = /^\s*version\s+"([^"]+)"\s*$/.freeze
  URL_VERSION_PATTERN = %r{
    ^\s*url\s+"https://github\.com/sebastian-software/dalo/releases/download/
    (?:dalo-)?v([^/"]+)/
    dalo-(\d+\.\d+\.\d+(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?)
    -(?:aarch64|x86_64)-(?:apple-darwin|unknown-linux-[a-z0-9-]+)\.tar\.gz"\s*$
  }x.freeze

  # Dalo dropped its Intel macOS build with 1.0, so only the Apple Silicon
  # archive is published. Fetching an Intel checksum here would abort every
  # release dispatch on a file that no longer exists.
  TARGET = "aarch64-apple-darwin"
  DEFAULT_FORMULA_PATH = File.expand_path("../../Formula/dalo.rb", __dir__)

  module_function

  def parse_tag(tag)
    match = TAG_PATTERN.match(tag.to_s)
    raise ArgumentError, "Invalid Dalo release tag: #{tag}" unless match

    match[1]
  end

  def parse_version(version_str)
    match = VERSION_PATTERN.match(version_str.to_s)
    raise ArgumentError, "Invalid semantic version: #{version_str}" unless match

    major = match[1].to_i
    minor = match[2].to_i
    patch = match[3].to_i
    prerelease = match[4] ? match[4].split(".") : []
    [major, minor, patch, prerelease]
  end

  def compare_prerelease_identifier(left, right)
    left_numeric = /\A\d+\z/.match?(left)
    right_numeric = /\A\d+\z/.match?(right)

    if left_numeric && right_numeric
      left.to_i <=> right.to_i
    elsif left_numeric
      -1
    elsif right_numeric
      1
    else
      left <=> right
    end
  end

  def compare_versions(left_str, right_str)
    l_maj, l_min, l_pat, l_pre = parse_version(left_str)
    r_maj, r_min, r_pat, r_pre = parse_version(right_str)

    core = [l_maj, l_min, l_pat] <=> [r_maj, r_min, r_pat]
    return core unless core.zero?

    return 0 if l_pre.empty? && r_pre.empty?
    return 1 if l_pre.empty?
    return -1 if r_pre.empty?

    [l_pre.length, r_pre.length].min.times do |i|
      cmp = compare_prerelease_identifier(l_pre[i], r_pre[i])
      return cmp unless cmp.zero?
    end

    l_pre.length <=> r_pre.length
  end

  def extract_current_version(formula_path)
    return nil unless File.exist?(formula_path)

    content = File.read(formula_path)
    if (explicit_match = EXPLICIT_VERSION_PATTERN.match(content))
      version = explicit_match[1]
      parse_version(version)
      return version
    end

    if (url_match = URL_VERSION_PATTERN.match(content))
      tag_version, archive_version = url_match[1], url_match[2]
      unless tag_version == archive_version
        raise ArgumentError,
              "Mismatched Dalo versions in #{formula_path}: tag #{tag_version} vs archive #{archive_version}"
      end

      parse_version(tag_version)
      return tag_version
    end

    raise ArgumentError, "Could not determine current Dalo version from #{formula_path}"
  end

  def decide_update(requested_version:, current_version:, allow_downgrade: false)
    parse_version(requested_version)
    return :bootstrap if current_version.nil?

    cmp = compare_versions(requested_version, current_version)
    if cmp.positive?
      :upgrade
    elsif cmp.zero?
      :current
    elsif allow_downgrade
      :rollback
    else
      :stale
    end
  end

  def commit_message_for(action, version)
    if action == :rollback
      "Rollback Dalo to #{version}"
    else
      "Update Dalo to #{version}"
    end
  end

  def fetch(uri, redirects_left = 5)
    response = Net::HTTP.get_response(uri)

    case response
    when Net::HTTPSuccess
      response.body
    when Net::HTTPRedirection
      raise "Too many redirects while fetching #{uri}" if redirects_left.zero?

      location = URI(response["location"] || raise("Redirect from #{uri} has no location"))
      raise "Refusing a non-HTTPS redirect from #{uri}" unless location.is_a?(URI::HTTPS)

      fetch(location, redirects_left - 1)
    else
      raise "Could not fetch #{uri}: HTTP #{response.code}"
    end
  end

  def render_formula(tag:, version:, checksum:)
    release_base = "https://github.com/sebastian-software/dalo/releases/download/#{tag}"
    archive = "dalo-#{version}-#{TARGET}.tar.gz"

    <<~RUBY
      class Dalo < Formula
        desc "Git-backed skill management for AI agents"
        homepage "https://dalo.sh"
        url "#{release_base}/#{archive}"
        sha256 "#{checksum}"
        license "MIT"

        # Dalo dropped its Intel macOS build with 1.0. Declaring the requirement
        # makes an Intel Mac fail with Homebrew's own architecture error instead of
        # a 404 on an archive that no release produces.
        depends_on arch: :arm64
        depends_on :macos

        def install
          bin.install "dalo"
          bash_completion.install "completions/dalo.bash" => "dalo"
          zsh_completion.install "completions/_dalo"
          fish_completion.install "completions/dalo.fish"
          man1.install "man/man1/dalo.1"
        end

        test do
          assert_match version.to_s, shell_output("\#{bin}/dalo --version")
        end
      end
    RUBY
  end

  def write_github_output(output_path, fields)
    return if output_path.nil? || output_path.empty?

    File.open(output_path, "a") do |file|
      fields.each do |key, value|
        file.puts("#{key}=#{value}")
      end
    end
  end

  def run(
    tag:,
    formula_path: DEFAULT_FORMULA_PATH,
    allow_downgrade: false,
    check_only: false,
    github_output: ENV["GITHUB_OUTPUT"],
    fetcher: method(:fetch),
    stdout: $stdout
  )
    version = parse_tag(tag)
    current_version = extract_current_version(formula_path)
    action = decide_update(
      requested_version: version,
      current_version: current_version,
      allow_downgrade: allow_downgrade
    )

    changed = %i[bootstrap upgrade rollback].include?(action)
    outputs = {
      "changed" => changed ? "true" : "false",
      "action" => action.to_s,
      "tag" => tag,
      "version" => version,
      "current_version" => current_version.to_s,
      "commit_message" => changed ? commit_message_for(action, version) : "",
    }

    case action
    when :current
      stdout.puts("Dalo formula is already at version #{version}; leaving #{formula_path} unchanged.")
      write_github_output(github_output, outputs)
      return outputs
    when :stale
      stdout.puts(
        "Skipping stale Dalo release #{version}; #{formula_path} is already at newer version #{current_version}. " \
        "Re-run via workflow_dispatch with allow_downgrade=true for an intentional rollback."
      )
      write_github_output(github_output, outputs)
      return outputs
    end

    if check_only
      stdout.puts("Dalo #{action}: #{current_version || 'none'} -> #{version}")
      write_github_output(github_output, outputs)
      return outputs
    end

    release_base = "https://github.com/sebastian-software/dalo/releases/download/#{tag}"
    archive = "dalo-#{version}-#{TARGET}.tar.gz"
    checksum_uri = URI("#{release_base}/#{archive}.sha256")
    checksum_match = /\A([0-9a-f]{64})\s+#{Regexp.escape(archive)}\s*\z/.match(fetcher.call(checksum_uri))
    raise "Invalid checksum file for #{archive}" unless checksum_match

    checksum = checksum_match[1]
    formula = render_formula(tag: tag, version: version, checksum: checksum)
    File.write(formula_path, formula)

    stdout.puts("Prepared Dalo #{action} candidate: #{current_version || 'none'} -> #{version}")
    write_github_output(github_output, outputs)
    outputs
  end
end

if $PROGRAM_NAME == __FILE__
  options = {
    allow_downgrade: false,
    formula_path: DaloFormulaUpdater::DEFAULT_FORMULA_PATH,
    check_only: false,
    github_output: ENV["GITHUB_OUTPUT"],
  }

  parser = OptionParser.new do |opts|
    opts.banner = "Usage: update_dalo_formula.rb [options] [dalo-]v<version>"
    opts.on("--allow-downgrade", "Explicitly allow rolling back to an older Dalo version") do
      options[:allow_downgrade] = true
    end
    opts.on("--formula PATH", "Path to Formula/dalo.rb") do |path|
      options[:formula_path] = path
    end
    opts.on("--check-only", "Compare versions without fetching checksums or writing the formula") do
      options[:check_only] = true
    end
    opts.on("--github-output PATH", "Append key=value outputs to PATH") do |path|
      options[:github_output] = path
    end
  end

  begin
    parser.parse!(ARGV)
    tag = ARGV.fetch(0) do
      warn parser.banner
      exit 1
    end
    if ARGV.length > 1
      warn parser.banner
      exit 1
    end

    DaloFormulaUpdater.run(
      tag: tag,
      formula_path: options[:formula_path],
      allow_downgrade: options[:allow_downgrade],
      check_only: options[:check_only],
      github_output: options[:github_output]
    )
  rescue StandardError => e
    abort e.message
  end
end

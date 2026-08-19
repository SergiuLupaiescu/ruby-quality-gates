#!/usr/bin/env ruby
# frozen_string_literal: true

# ruby-quality-gates — PostToolUse hook.
#
# Runs fast Ruby analyzers against the single file Claude just edited and feeds the
# results back into context, so the agent corrects its own smells before a human ever
# sees the diff.
#
# Contract: reads a Claude Code PostToolUse payload on stdin, writes a
# `hookSpecificOutput.additionalContext` document on stdout. ALWAYS exits 0 — a linting
# hook must never break the user's session.

require "json"
require "open3"
require "tempfile"

module RubyQualityGates
  # RuboCop's server mode needs `fork`, which Windows does not provide. Without it the
  # binary prints "server is not supported by this Ruby" and lints nothing, so the flag
  # must only be passed where it actually works.
  SERVER_SUPPORTED = Process.respond_to?(:fork)

  # Basenames without a `.rb`-family extension that are still Ruby source.
  RUBY_BASENAMES = %w[Rakefile Gemfile Guardfile Capfile config.ru].freeze

  # Extensions treated as Ruby source.
  RUBY_EXTENSIONS = %w[.rb .rake .gemspec .ru].freeze

  # Tools whose edits should trigger analysis.
  EDIT_TOOLS = %w[Edit Write MultiEdit NotebookEdit].freeze

  # Maximum findings surfaced per analyzer, to bound context cost. Any overflow is
  # reported as a count so the agent knows the list was truncated.
  MAX_FINDINGS = 12

  # Maps a Reek smell to the refactoring that resolves it. Raw analyzer output makes
  # models thrash; naming the fix is what turns a warning into an action.
  SMELL_GUIDANCE = {
    "FeatureEnvy" => "move this behavior onto the class it keeps referring to",
    "UtilityFunction" => "make it a module function, or give it real instance state",
    "TooManyStatements" => "extract cohesive statement groups into named private methods",
    "DuplicateMethodCall" => "assign the repeated call to a local variable",
    "NestedIterators" => "extract the inner block into its own method",
    "UncommunicativeVariableName" => "rename to describe the value's role, not its type",
    "UncommunicativeParameterName" => "rename to describe the parameter's role",
    "UncommunicativeMethodName" => "rename to state what the method does",
    "LongParameterList" => "group related parameters into a value object or keyword args",
    "ControlParameter" => "split into two methods instead of branching on a caller's flag",
    "BooleanParameter" => "split into two explicitly named methods",
    "TooManyInstanceVariables" => "extract a collaborator that owns a subset of this state",
    "RepeatedConditional" => "replace the repeated condition with polymorphism",
    "InstanceVariableAssumption" => "initialize the ivar in the constructor",
    "ManualDispatch" => "prefer polymorphism over manual respond_to? dispatch",
    "NilCheck" => "avoid the nil check — use a null object or a safe default",
    "TooManyMethods" => "split the class along its distinct responsibilities",
    "LongYieldList" => "yield a single object instead of many positional values"
  }.freeze

  # A single analyzer result.
  Finding = Struct.new(:line, :label, :message, :hint, keyword_init: true)

  # Parses the hook payload delivered on stdin.
  class Payload
    # @return [String, nil] absolute path of the edited file
    attr_reader :file_path

    # @return [String, nil] project directory the session is running in
    attr_reader :cwd

    # @param raw [String] JSON payload from stdin
    def initialize(raw)
      data = JSON.parse(raw)
      @tool_name = data["tool_name"].to_s
      @file_path = data.dig("tool_input", "file_path")
      @cwd = data["cwd"]
    rescue JSON::ParserError
      @tool_name = ""
    end

    # @return [Boolean] true when this payload is an edit to a Ruby source file
    def ruby_edit?
      return false unless EDIT_TOOLS.include?(@tool_name)
      return false if @file_path.nil? || @file_path.empty?
      return false unless File.file?(@file_path)

      RUBY_EXTENSIONS.include?(File.extname(@file_path)) ||
        RUBY_BASENAMES.include?(File.basename(@file_path))
    end
  end

  # Shared behavior for shelling out to an analyzer.
  #
  # Analyzers exit non-zero when they find something, so exit status is not a useful
  # signal. Unparseable output is recorded in {#error} rather than swallowed, because a
  # gate that fails silently is indistinguishable from a clean file.
  class Analyzer
    # @return [Array<Finding>] findings from the last run
    attr_reader :findings

    # @return [String, nil] why this analyzer produced nothing usable
    attr_reader :error

    # @param path [String] file to analyze
    def initialize(path)
      @path = path
      @findings = []
      @error = nil
    end

    # @return [Array<Finding>] findings, or an empty array if the analyzer was unusable
    def run
      raw = capture
      return @findings if raw.nil? || raw.strip.empty?

      @findings = parse(raw)
    rescue JSON::ParserError
      @error = "#{name} produced unparseable output"
      @findings
    rescue StandardError => e
      @error = "#{name} could not run (#{e.class})"
      @findings
    end

    # @return [String] human-facing analyzer name
    def name = self.class.name.split("::").last

    private

    # @return [String, nil] raw analyzer output
    def capture
      stdout, = Open3.capture3(command)
      stdout
    end

    # Shell-safe, forward-slashed path. Windows temp paths arrive with backslashes.
    # @param path [String] path to quote
    # @return [String] quoted path
    def quote(path) = %("#{path.tr('\\', '/')}")
  end

  # Runs RuboCop and splits results into auto-correctable noise and offenses that need
  # judgment, so the agent never hand-fixes formatting.
  class RuboCop < Analyzer
    # Cop reported when the file cannot be parsed at all.
    SYNTAX_COP = "Lint/Syntax"

    # @return [Integer] count of offenses `rubocop -A` would fix on its own
    attr_reader :correctable_count

    def initialize(path)
      super
      @correctable_count = 0
    end

    private

    # RuboCop writes config warnings ("the following cops were added…") to stdout, which
    # corrupts JSON parsed from there. `--out` sends formatter output to a file instead,
    # keeping the two streams apart.
    def capture
      Tempfile.create(["rubocop", ".json"]) do |out|
        out.close
        Open3.capture3("#{command} --out #{quote(out.path)}")
        File.read(out.path)
      end
    end

    # `--force-exclusion` makes RuboCop honour .rubocop.yml excludes even though the file
    # is passed explicitly, so vendored code stays out of the loop.
    def command
      flags = ["--format json", "--force-exclusion"]
      flags << "--server" if SERVER_SUPPORTED
      "rubocop #{flags.join(' ')} #{quote(@path)}"
    end

    def parse(raw)
      offenses = JSON.parse(raw).fetch("files", []).flat_map { |file| file["offenses"] || [] }
      syntax = offenses.select { |offense| offense["cop_name"] == SYNTAX_COP }
      return collapse_syntax(syntax) if syntax.any?

      @correctable_count = offenses.count { |offense| offense["correctable"] }
      offenses.reject { |offense| offense["correctable"] }.map do |offense|
        Finding.new(
          line: offense.dig("location", "start_line"),
          label: offense["cop_name"],
          message: offense["message"],
          hint: nil
        )
      end
    end

    # When RuboCop cannot parse a file, every other cop result is noise, so the offenses
    # collapse to one actionable line. A complaint naming the parser version means the
    # project is missing TargetRubyVersion — RuboCop defaults to Ruby 2.7 and reports all
    # modern syntax (endless methods, hash shorthand) as broken.
    #
    # @param syntax [Array<Hash>] Lint/Syntax offenses
    # @return [Array<Finding>] a single finding
    def collapse_syntax(syntax)
      stale = syntax.any? { |offense| offense["message"].to_s.include?("parser") }
      hint = if stale
               "RuboCop is parsing with an older Ruby than this file targets — set " \
                 "AllCops/TargetRubyVersion in .rubocop.yml. The offenses above are not real."
             end
      first = syntax.first
      [Finding.new(
        line: first.dig("location", "start_line"),
        label: SYNTAX_COP,
        message: first["message"].to_s.lines.first.to_s.strip,
        hint: hint
      )]
    end
  end

  # Runs Reek and attaches the refactoring that resolves each smell.
  class Reek < Analyzer
    private

    def command = "reek --format json #{quote(@path)}"

    def parse(raw)
      JSON.parse(raw).map do |smell|
        type = smell["smell_type"]
        Finding.new(
          line: Array(smell["lines"]).first,
          label: "#{type} (#{smell['context']})",
          message: smell["message"],
          hint: SMELL_GUIDANCE[type]
        )
      end
    end
  end

  # Formats analyzer results into the block injected back into Claude's context.
  class Report
    # @param path [String] analyzed file
    # @param rubocop [RuboCop] completed RuboCop run
    # @param reek [Reek, nil] completed Reek run, or nil when skipped
    def initialize(path:, rubocop:, reek:)
      @path = path
      @rubocop = rubocop
      @reek = reek
    end

    # @return [Boolean] true when there is nothing worth telling the agent
    def empty?
      @rubocop.findings.empty? && smells.empty? && @rubocop.correctable_count.zero? && errors.empty?
    end

    # @return [String] the additionalContext body
    def to_s
      sections = ["ruby-quality-gates — #{File.basename(@path)}"]
      sections << correctable_section if @rubocop.correctable_count.positive?
      sections << section("RuboCop — needs a decision", @rubocop.findings) if @rubocop.findings.any?
      sections << section("Reek — design smells", smells) if smells.any?
      sections << "Gate warnings: #{errors.join('; ')}" if errors.any?
      sections << "Fix what you introduced. Pre-existing issues are not your concern " \
                  "unless the user asked for them."
      sections.join("\n\n")
    end

    private

    def smells = @reek ? @reek.findings : []

    def errors = [@rubocop.error, @reek&.error].compact

    def correctable_section
      count = @rubocop.correctable_count
      plural = count == 1 ? "" : "s"
      "#{count} auto-correctable offence#{plural} — do not hand-edit these, run:\n" \
        "  rubocop -A --force-exclusion \"#{@path}\""
    end

    def section(title, findings)
      shown = findings.take(MAX_FINDINGS)
      lines = shown.map do |finding|
        text = +"  L#{finding.line || '?'}  #{finding.label}: #{finding.message}"
        text << "\n        → #{finding.hint}" if finding.hint
        text
      end
      omitted = findings.size - shown.size
      lines << "  (+#{omitted} more not shown)" if omitted.positive?
      "#{title}\n#{lines.join("\n")}"
    end
  end

  module_function

  # Reads stdin, analyzes the edited file, and emits additionalContext if warranted.
  # @return [void]
  def call
    return if ENV["RUBY_GATES_DISABLE"] == "1"

    payload = Payload.new($stdin.read)
    return unless payload.ruby_edit?

    Dir.chdir(payload.cwd) if payload.cwd && File.directory?(payload.cwd)

    rubocop = RuboCop.new(payload.file_path).tap(&:run)
    reek = ENV["RUBY_GATES_SKIP_REEK"] == "1" ? nil : Reek.new(payload.file_path).tap(&:run)

    report = Report.new(path: payload.file_path, rubocop: rubocop, reek: reek)
    return if report.empty?

    puts JSON.generate(
      hookSpecificOutput: {
        hookEventName: "PostToolUse",
        additionalContext: report.to_s
      }
    )
  end
end

begin
  RubyQualityGates.call
rescue StandardError
  # A quality gate that breaks the session is worse than no gate.
  nil
end
exit 0

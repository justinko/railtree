module Railtree
  # One formatter for Rails configuration, automatic isolation and cleanup.
  # A canonical path is sufficient even after Git removes the checkout.
  class DatabaseNames
    COMPACT = "compact"
    DIRECTORY = "directory"
    # Rails appends the worker number after resolving database.yml.
    WORKER_SUFFIX_BYTES = "_999999".bytesize

    def self.scheme(record)
      raise Error, "Invalid worktree record" unless record.is_a?(Hash)
      scheme = record.fetch("database_naming", COMPACT)
      raise Error, "Unknown worktree database naming scheme" unless [ COMPACT, DIRECTORY ].include?(scheme)
      scheme
    end

    def self.budget(env, limit)
      env == "test" ? limit - WORKER_SUFFIX_BYTES : limit
    end

    def initialize(path, app, scheme: DIRECTORY)
      @path = path
      @app = app
      @scheme = scheme
    end

    def build(env, role = nil, base: @app, limit: 63)
      suffix = [ env, role ].compact.join("_")
      token = if @scheme == COMPACT
        GitWorktree.identity_for(@path)
      else
        # The boundary between base and slug can move when the slug is shortened.
        # Include both app and database base in the hash to keep them distinct.
        hash = GitWorktree.hash_for("#{@path}\0#{@app}\0#{base}")
        max_slug = self.class.budget(env, limit) - "#{base}__#{hash}_#{suffix}".bytesize
        slug = GitWorktree.slug_for(@path, max_length: [ max_slug, 1 ].max)
        "#{slug}_#{hash}"
      end
      "#{base}_#{token}_#{suffix}"
    end

    def development(roles)
      [ build("development") ] + (roles - [ "primary" ]).map { |role| build("development", role) }
    end

    def overlaps?(other, roles)
      # Parallel workers share their test primary's prefix.
      build("test") == other.build("test") || development(roles).intersect?(other.development(roles))
    end

    # The original rewrite only exempted the app's conventional names. Custom
    # sources can already contain the identity and still need it appended again.
    def isolated_source?(name, env, limit:)
      return isolated?(name, env, limit:) unless @scheme == COMPACT

      standard = build(env)
      name.bytesize <= self.class.budget(env, limit) && (name == standard || name.start_with?("#{standard}_"))
    end

    def isolated?(name, env, limit:)
      return false if name.bytesize > self.class.budget(env, limit)
      if name.start_with?("#{@app}_")
        # Railtree.database uses the PostgreSQL limit even in a MySQL app.
        name.scan(/_[0-9a-f]{8}_#{Regexp.escape(env)}(?=_|\z)/) do
          tail = Regexp.last_match.post_match
          role = tail.delete_prefix("_") unless tail.empty?
          return true if name == build(env, role, limit:) || (limit != 63 && name == build(env, role))
        end
      end

      # Custom bases can contain underscores, but never get a role suffix.
      match = /_[0-9a-f]{8}_#{Regexp.escape(env)}\z/.match(name)
      return false unless match
      prefix = match.pre_match
      while (boundary = prefix.rindex("_"))
        prefix = prefix[0...boundary]
        return true if name == build(env, base: prefix, limit:)
      end
      false
    end
  end
end

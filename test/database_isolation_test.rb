require "test_helper"
require "active_record"
require "railtree/database_isolation"

class DatabaseIsolationTest < Minitest::Test
  include RepositoryFixture

  def setup
    super
    @tree = Railtree::GitWorktree.new(@linked)
    @config = Railtree::Config.new("name" => "shop")
    @isolation = Railtree::DatabaseIsolation.new(@config, @tree)
    @env = ENV.to_h.select { |key, _| key.end_with?("DATABASE_URL") }
    @env.each_key { |key| ENV.delete(key) }
  end

  def teardown
    ENV.update(@env)
    super
  end

  def test_adapts_server_names_once_and_preserves_replicas_and_production
    token = "feature_worktree_#{database_hash(@tree.root)}"
    jobs = "feature_worktree_#{database_hash(@tree.root, "jobs")}"
    analytics = "feature_worktree_#{database_hash(@tree.root, "analytics")}"
    %w[postgresql mysql2 trilogy].each do |adapter|
      base = { "adapter" => adapter, "database" => "shop_development", "pool" => 8 }
      original = {
        "development" => {
          "primary" => base,
          "reader" => base.merge("replica" => true),
          "queue" => base.merge("database" => "jobs"),
          "analytics" => base.merge("database" => "analytics_development"),
          "cache" => base.merge("database" => @config.database_name("development", "cache", worktree: @tree))
        },
        "test" => {
          "primary" => base.merge("database" => "jobs"),
          "analytics" => base.merge("database" => "analytics_test")
        },
        "production" => base.merge("database" => "shop_live")
      }
      isolated = @isolation.apply(original)
      dev = isolated.fetch("development")
      assert_equal "shop_#{token}_development", dev["primary"]["database"]
      assert_equal dev["primary"]["database"], dev["reader"]["database"]
      assert_equal 8, dev["primary"]["pool"]
      assert_equal "jobs_#{jobs}_development", dev["queue"]["database"]
      # Non-conventional names ending in _development insert worktree token before _development instead of duplicating it.
      assert_equal "analytics_#{analytics}_development", dev["analytics"]["database"]
      assert_equal "jobs_#{jobs}_test", isolated["test"]["primary"]["database"]
      assert_equal "analytics_#{analytics}_test", isolated["test"]["analytics"]["database"]
      assert_equal isolated, @isolation.apply(isolated)
      assert_equal original["development"]["cache"], dev["cache"]
      assert_equal original["production"], isolated["production"]
      assert_equal "shop_development", base["database"]
    end
  end

  def test_keeps_full_directory_slug_when_it_fits_and_shortens_only_when_needed
    redesign = File.join(@directory, "checkout-redesign")
    refunds = File.join(@directory, "checkout-refunds")
    long_dir = File.join(@directory, "add-multi-currency-checkout-redesign-experiment")
    [ redesign, refunds, long_dir ].each { |path| git(@main, "worktree", "add", "--quiet", "--detach", path) }

    redesign_tree = Railtree::GitWorktree.new(redesign)
    refunds_tree = Railtree::GitWorktree.new(refunds)
    assert_equal "checkout_#{Railtree::GitWorktree.hash_for(redesign)}", redesign_tree.identity
    assert_equal "checkout_#{Railtree::GitWorktree.hash_for(refunds)}", refunds_tree.identity

    raw = {
      "development" => {
        "primary" => { "adapter" => "postgresql", "database" => "shop_development" },
        "queue" => { "adapter" => "postgresql", "database" => "shop_development_queue" }
      },
      "test" => { "adapter" => "postgresql", "database" => "shop_test" }
    }
    redesign_dbs = Railtree::DatabaseIsolation.new(@config, redesign_tree).apply(raw)
    refunds_dbs = Railtree::DatabaseIsolation.new(@config, refunds_tree).apply(raw)
    assert_equal "shop_checkout_redesign_#{database_hash(redesign)}_development",
      redesign_dbs.dig("development", "primary", "database")
    assert_equal "shop_checkout_redesign_#{database_hash(redesign)}_development_queue",
      redesign_dbs.dig("development", "queue", "database")
    assert_equal "shop_checkout_redesign_#{database_hash(redesign)}_test",
      redesign_dbs.dig("test", "database")
    assert_equal "shop_checkout_refunds_#{database_hash(refunds)}_development",
      refunds_dbs.dig("development", "primary", "database")

    long_tree = Railtree::GitWorktree.new(long_dir)
    long_hash = database_hash(long_dir)
    { "postgresql" => 63, "mysql2" => 64, "trilogy" => 64 }.each do |adapter, limit|
      adapter_raw = {
        "development" => {
          "primary" => { "adapter" => adapter, "database" => "shop_development" },
          "queue" => { "adapter" => adapter, "database" => "shop_development_queue" }
        },
        "test" => { "adapter" => adapter, "database" => "shop_test" }
      }
      isolation = Railtree::DatabaseIsolation.new(@config, long_tree)
      isolated = isolation.apply(adapter_raw)
      assert_equal isolated, isolation.apply(isolated)
      helper = @config.database_name("development", "queue", worktree: long_tree)
      adapter_raw["development"]["queue"]["database"] = helper
      assert_equal helper, isolation.apply(adapter_raw).dig("development", "queue", "database")
      dev_primary = isolated.dig("development", "primary", "database")
      dev_queue = isolated.dig("development", "queue", "database")
      test_primary = isolated.dig("test", "database")

      assert_operator dev_primary.bytesize, :<=, limit
      assert_operator dev_queue.bytesize, :<=, limit
      assert_operator (test_primary + "_999999").bytesize, :<=, limit
      assert_includes dev_primary, "_#{long_hash}_development"
      assert_includes dev_queue, "_#{long_hash}_development_queue"
      assert_includes test_primary, "_#{long_hash}_test"
      refute_includes dev_primary, "__"
      refute_includes dev_queue, "__"
      refute_includes test_primary, "__"
      assert_operator dev_primary.bytesize, :>, "shop_#{long_tree.identity}_development".bytesize
    end
  end

  def test_truncated_slugs_distinguish_monorepo_apps_on_both_naming_paths
    path = File.join(@directory, "checkout-checkout-button")
    git(@main, "worktree", "add", "--quiet", "--detach", path)
    tree = Railtree::GitWorktree.new(path)
    %w[postgresql mysql2 trilogy].each do |adapter|
      names = %w[shop shop_checkout].map do |app|
        config = Railtree::Config.new("name" => app)
        role = "analytics_reporting"
        source = { "adapter" => adapter, "database" => "#{app}_development_#{role}" }
        isolation = Railtree::DatabaseIsolation.new(config, tree)
        isolated = isolation.apply("development" => { role => source })
        assert_equal isolated, isolation.apply(isolated)
        name = isolated.dig("development", role, "database")
        assert_equal config.database_name("development", role, worktree: tree, limit: adapter == "postgresql" ? 63 : 64), name
        name
      end
      refute_equal(*names)
    end
  end

  def test_only_accepts_an_exact_checkout_slug_with_the_right_hash_and_budget
    %w[postgresql mysql2 trilogy].each do |adapter|
      name = @config.database_name("development", worktree: @tree)
      [ "other", "f" ].each do |slug|
        source = name.sub("feature_worktree", slug)
        raw = { "development" => { "adapter" => adapter, "database" => source } }
        isolated = @isolation.apply(raw)
        refute_equal source, isolated.dig("development", "database")
        assert_equal isolated, @isolation.apply(isolated)
      end
    end
  end

  def test_shortened_names_cannot_overlap_another_checkout_before_role_registration
    other = "#{@linked} extra"
    git(@main, "worktree", "add", "--quiet", "--detach", other)
    with_shared_database_hash do
      %w[postgresql mysql2 trilogy].each do |adapter|
        # Only the long role and custom base leave too little room to distinguish the directories.
        @isolation.apply("development" => { "adapter" => adapter, "database" => "shop_development" })
        %w[shop_development_analytics_reporting_archive long_custom_reporting_database].each do |source|
          error = assert_raises(Railtree::Error) do
            @isolation.apply("development" => { "adapter" => adapter, "database" => source })
          end
          assert_includes error.message, "Another worktree may own"
        end
      end
    end
  end

  def test_distinct_names_cannot_collapse_onto_one_worktree_database
    %w[postgresql mysql2 trilogy].each do |adapter|
      writer = { "adapter" => adapter, "database" => "shop_development" }
      roles = { "primary" => writer, "jobs" => writer.merge("database" => "shop") }
      [ roles, roles.to_a.reverse.to_h ].each do |order|
        error = assert_raises(Railtree::Error) { @isolation.apply("development" => order) }
        assert_includes error.message, "development.primary"
        assert_includes error.message, "development.jobs"
      end
    end
  end

  def test_reserves_space_for_parallel_worker_suffixes_only_in_test
    min_token = "f_12345678"
    { "postgresql" => 63, "mysql2" => 64, "trilogy" => 64 }.each do |adapter, limit|
      suffix = "_999999"
      base = "x" * (limit - suffix.bytesize - "_#{min_token}_test".bytesize)
      db = { "adapter" => adapter, "database" => base }
      name = @isolation.apply("test" => db).dig("test", "database")
      assert_equal limit, (name + suffix).bytesize
      [ 1, suffix.bytesize ].each do |extra|
        assert_raises(Railtree::Error) { @isolation.apply("test" => db.merge("database" => base + "x" * extra)) }
      end

      db["database"] = "x" * (limit - "_#{min_token}_development".bytesize)
      assert_equal limit, @isolation.apply("development" => db).dig("development", "database").bytesize
      assert_raises(Railtree::Error) { @isolation.apply("development" => db.merge("database" => db["database"] + "x")) }
    end
  end

  def test_unmanaged_database_must_be_explicitly_shared
    raw = { "test" => { "catalog" => { "adapter" => "postgresql", "database" => "external", "database_tasks" => false } } }
    assert_raises(Railtree::Error) { @isolation.apply(raw) }
    config = Railtree::Config.new("name" => "shop", "database" => { "external" => [ "catalog" ] })
    assert_equal raw, Railtree::DatabaseIsolation.new(config, @tree).apply(raw)
  end

  def test_unsafe_or_ambiguous_database_configuration
    [ { "url" => "postgresql://localhost/shared" },
      { "adapter" => "postgresql", "database" => "x" * 60 },
      { "adapter" => "other", "database" => "shared" },
      { "adapter" => "sqlite3", "database" => "../shared.sqlite3" },
      { "adapter" => "sqlite3", "database" => "file:/tmp/shared.db" } ].each do |db|
      assert_raises(Railtree::Error) { @isolation.apply("test" => db) }
    end
    File.symlink(@main, File.join(@linked, "storage"))
    assert_raises(Railtree::Error) do
      @isolation.apply("test" => { "adapter" => "sqlite3", "database" => "storage/test.sqlite3" })
    end
  end

  private
    def database_hash(path, base = "shop")
      Digest::SHA256.hexdigest([ path, "shop", base ].join("\0"))[0, 8]
    end
end

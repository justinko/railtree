require "test_helper"
require "open3"
require "pathname"
require "railtree/doctor"

class DoctorTest < Minitest::Test
  def test_local_path_accepts_symlinked_rails_root_ancestor_and_rejects_internal_symlinks
    Dir.mktmpdir("railtree-doctor") do |dir|
      real_root = File.join(File.realpath(dir), "real-app")
      symlink_parent = File.join(dir, "alias")
      FileUtils.mkdir_p(File.join(real_root, "storage"))
      FileUtils.mkdir_p(File.join(real_root, "outside"))
      File.symlink(File.dirname(real_root), symlink_parent)
      File.symlink(File.join(real_root, "outside"), File.join(real_root, "linked_storage"))

      aliased_root = File.join(symlink_parent, "real-app")
      script = <<~RUBY
        $LOAD_PATH.unshift #{LIB.inspect}
        require "pathname"
        require "railtree/doctor"
        module Rails
          def self.root = Pathname(#{aliased_root.inspect})
        end
        doctor = Railtree::Doctor.new(Rails.root.to_s)
        results = [
          doctor.send(:local_path?, "storage"),
          doctor.send(:local_path?, Rails.root.join("storage")),
          doctor.send(:local_path?, File.join(#{real_root.inspect}, "storage")),
          doctor.send(:local_path?, "linked_storage"),
          doctor.send(:local_path?, "../outside"),
          doctor.send(:local_path?, "")
        ]
        puts JSON.generate(results)
      RUBY

      output, status = Open3.capture2e(RbConfig.ruby, "-rjson", "-e", script)
      assert status.success?, output
      assert_equal [ true, true, true, false, false, false ], JSON.parse(output.lines.last)
    end
  end

  def test_isolated_database_recognizes_full_slug_names_for_this_checkout_only
    Dir.mktmpdir("railtree-doctor-db") do |dir|
      root = File.join(File.realpath(dir), "checkout-redesign")
      FileUtils.mkdir_p(root)
      hash = Digest::SHA256.hexdigest("#{root}\0shop\0shop")[0, 8]
      script = <<~RUBY
        $LOAD_PATH.unshift #{LIB.inspect}
        require "railtree/doctor"
        Db = Data.define(:adapter, :database, :env_name)
        tree = Railtree::GitWorktree.new(#{root.inspect})
        Railtree.define_singleton_method(:current) { tree }
        Railtree.define_singleton_method(:config) { Railtree::Config.new("name" => "shop") }
        doctor = Railtree::Doctor.new(#{root.inspect})
        cases = [
          Db.new("postgresql", "shop_checkout_redesign_#{hash}_development", "development"),
          Db.new("postgresql", "shop_checkout_redesign_#{hash}_development_queue", "development"),
          Db.new("postgresql", "shop_c_#{hash}_development_#{"r" * 35}", "development"),
          Db.new("postgresql", "shop_other_#{hash}_development", "development"),
          Db.new("postgresql", "shop_c_#{hash}_test", "test"),
          Db.new("postgresql", "shop_development", "development"),
          Db.new("postgresql", "shop_checkout_redesign_00000000_development", "development"),
          Db.new("postgresql", "shop_checkout_redesign_#{hash}_test", "development")
        ]
        puts JSON.generate(cases.map { |db| doctor.send(:isolated_database?, db) })
      RUBY

      output, status = Open3.capture2e(RbConfig.ruby, "-rjson", "-e", script)
      assert status.success?, output
      assert_equal [ true, true, true, false, false, false, false, false ], JSON.parse(output.lines.last)
    end
  end
end

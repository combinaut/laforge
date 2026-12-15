require "rails/generators"
require "rails/generators/active_record"

module Laforge
  module Generators
    # Used to upgrade an existing install by adding `member_key` to `laforge_precedence_rules`, for precedence orders
    # on one member of a tracked association
    class MemberPrecedenceGenerator < Rails::Generators::Base
      include ActiveRecord::Generators::Migration
      source_root File.join(__dir__, "templates")

      desc "Adds member_key to laforge_precedence_rules, for precedence orders on one member of a tracked association."

      def copy_templates
        migration_template "member_precedence_migration.rb", "db/migrate/add_member_key_to_laforge_precedence_rules.rb", migration_version: migration_version
      end

      def migration_version
        "[#{ActiveRecord::VERSION::MAJOR}.#{ActiveRecord::VERSION::MINOR}]"
      end
    end
  end
end

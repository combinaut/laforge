require 'spec_helper'

# The upgrades the README documents, from 0.0.1.alpha to 1.0 and then from 1.1 and 1.3, run in their order on the
# 0.0.1.alpha schema and back again.
# It replaces LaForge's tables, so it puts them back as laforge:install creates them when it is done.
describe 'The upgrade migrations' do
  self.use_transactional_tests = false # MySQL commits a schema change at once

  let(:tables) { %i[laforge_precedence_rules laforge_data_entries laforge_data_sources] } # those referencing sources first
  let(:upgrades) do
    {
      'precedence_rules_migration' => 'MoveLaforgePrioritiesToPrecedenceRules',
      'recorded_at_migration' => 'AddRecordedAtToLaforgeDataEntries',
      'active_sources_migration' => 'AddActiveToLaforgeDataSources',
      'expiry_migration' => 'AddExpiryToLaforgeDataEntriesAndPrecedenceRules',
      'rulesets_migration' => 'AddRulesetToLaforgePrecedenceRules',
      'expires_when_migration' => 'AddExpiresWhenToLaforgeDataEntriesAndPrecedenceRules',
      'source_key_migration' => 'RenameNameToKeyOnLaforgeDataSources',
      'member_precedence_migration' => 'AddMemberKeyToLaforgePrecedenceRules'
    }
  end

  # The schema laforge:install created in 0.0.1.alpha, with the whole-second timestamps the Rails of its day created
  let(:alpha_migration) do
    Class.new(ActiveRecord::Migration[ActiveRecord::Migration.current_version]) do
      def change
        create_table :laforge_data_sources do |t|
          t.text :name
          t.integer :priority
          t.timestamps precision: nil, null: false
        end

        create_table :laforge_data_entries do |t|
          t.belongs_to :record, polymorphic: true, null: false, index: false
          t.string :attribute_name, null: false
          t.belongs_to :source, null: false, index: false
          t.json :value
          t.integer :priority
          t.timestamps precision: nil, null: false
        end

        add_index :laforge_data_entries, [:record_id, :record_type, :attribute_name, :source_id], name: :index_laforge_data_entries_on_record_and_attribute_and_source
      end
    end
  end

  let(:connection) { ActiveRecord::Base.connection }

  def migration(template_name, migration_class_name)
    migration_version = "[#{ActiveRecord::VERSION::MAJOR}.#{ActiveRecord::VERSION::MINOR}]"
    template = File.read(File.expand_path("../../lib/generators/laforge/templates/#{template_name}.rb.tt", __dir__))
    Module.new.tap { |namespace| namespace.module_eval(ERB.new(template).result(binding)) }.const_get(migration_class_name)
  end

  def migrate(migration_class, direction)
    ActiveRecord::Migration.suppress_messages { migration_class.migrate(direction) }
  end

  def drop_tables
    tables.each { |table| connection.drop_table(table, if_exists: true) }
  end

  # Each table's columns, indexes and foreign keys, regardless of the order they were added in
  def schema
    tables.select { |table| connection.table_exists?(table) }.index_with do |table|
      {
        columns: connection.columns(table).map { |column| [column.name, column.sql_type, column.null, column.default, column.collation.to_s] }.sort,
        indexes: connection.indexes(table).map { |index| [index.name, index.columns, index.unique] }.sort,
        foreign_keys: connection.foreign_keys(table).map { |key| [key.column, key.to_table, key.on_delete] }.sort
      }
    end
  end

  # `installed` with the created_at and updated_at of `alpha`, since an upgrade keeps those columns of the tables it
  # finds, and nothing compares them
  def with_timestamps_of(alpha, installed)
    installed.to_h do |table, definition|
      timestamps = alpha.fetch(table, { columns: [] })[:columns].select { |column_name, *| %w[created_at updated_at].include?(column_name) }.index_by(&:first)
      [table, definition.merge(columns: definition[:columns].map { |column| timestamps.fetch(column.first, column) })]
    end
  end

  around do |example|
    drop_tables
    example.run
  ensure
    drop_tables
    migrate(migration('migration', 'AddLaforgeDataSourcesAndEntries'), :up)
    [LaForge::DataSource, LaForge::DataEntry, LaForge::PrecedenceRule].each(&:reset_column_information)
  end

  it 'reaches the schema laforge:install creates, apart from the precision of the timestamps it finds, and goes back to the 0.0.1.alpha schema with its priorities' do
    migrate(migration('migration', 'AddLaforgeDataSourcesAndEntries'), :up)
    installed = schema
    drop_tables

    migrate(alpha_migration, :up)
    alpha = schema
    connection.execute("INSERT INTO laforge_data_sources (id, name, priority, created_at, updated_at) VALUES (1, 'Cadastre', 10, NOW(), NOW()), (2, 'Map Editor', 20, NOW(), NOW())")
    connection.execute(<<~SQL)
      INSERT INTO laforge_data_entries (record_type, record_id, attribute_name, source_id, value, priority, created_at, updated_at)
      VALUES ('Place', 1, 'name', 1, '"Harbor Building"', 30, NOW(), NOW()), ('Place', 1, 'name', 2, '"Harbour Building"', NULL, NOW(), NOW())
    SQL

    upgrades.each { |template_name, migration_class_name| migrate(migration(template_name, migration_class_name), :up) }
    expect(schema).to eq(with_timestamps_of(alpha, installed))
    expect(connection.select_rows('SELECT record_type, record_id, attribute_name, source_id, precedence, ruleset FROM laforge_precedence_rules ORDER BY id'))
      .to eq([['', 0, '', 1, 10, ''], ['', 0, '', 2, 20, ''], ['Place', 1, 'name', 1, 30, '']])

    connection.execute("INSERT INTO laforge_precedence_rules (source_id, precedence, ruleset, recorded_at, created_at, updated_at) VALUES (2, 5, 'north', NOW(), NOW(), NOW())")
    upgrades.reverse_each { |template_name, migration_class_name| migrate(migration(template_name, migration_class_name), :down) }
    expect(schema).to eq(alpha)
    expect(connection.select_rows('SELECT name, priority FROM laforge_data_sources ORDER BY id')).to eq([['Cadastre', 10], ['Map Editor', 20]]) # not the ruleset's 5
    expect(connection.select_rows('SELECT source_id, priority FROM laforge_data_entries ORDER BY id')).to eq([[1, 30], [2, nil]])
  end

  describe 'the source key migration' do
    let(:source_key_migration) { migration('source_key_migration', 'RenameNameToKeyOnLaforgeDataSources') }

    before { connection.create_table(:laforge_data_sources) { |t| t.text :name } }

    def insert_sources(*names)
      names.each { |name| connection.execute("INSERT INTO laforge_data_sources (name) VALUES (#{connection.quote(name)})") }
    end

    it 'raises before changing anything when a source has no name or a blank one, naming its id' do
      insert_sources('cadastre', nil, '  ', "\t\n")

      expect { migrate(source_key_migration, :up) }.to raise_error(/Give these LaForge data sources a name before migrating, as each becomes the source's required key: source ids 2, 3, 4/)
      expect(connection.column_exists?(:laforge_data_sources, :name)).to be(true)
    end

    it 'raises before changing anything when a name is all digits, which LaForge would read as a source id' do
      insert_sources('cadastre', '2024', 'route_66')

      expect { migrate(source_key_migration, :up) }.to raise_error(/Add a letter to these LaForge data source names before migrating, as LaForge reads an all-digit key as a source id: 2024\z/)
      expect(connection.column_exists?(:laforge_data_sources, :name)).to be(true)
    end

    it 'raises before changing anything when a name is longer than 255 characters' do
      insert_sources('c' * 256)

      expect { migrate(source_key_migration, :up) }.to raise_error(/Shorten these LaForge data source names to 255 characters before migrating/)
      expect(connection.column_exists?(:laforge_data_sources, :name)).to be(true)
    end

    it 'raises before changing anything when sources share a name, ignoring case as the default collation does' do
      insert_sources('cadastre', 'Cadastre', 'map_editor', 'geocoder', 'geocoder')

      expect { migrate(source_key_migration, :up) }.to raise_error(/LaForge data sources share names \(cadastre, Cadastre; geocoder, geocoder\)\. Rename all but one of each before migrating/)
      expect(connection.column_exists?(:laforge_data_sources, :name)).to be(true)
    end

    it 'makes key a required string with a unique index, keeping each name' do
      insert_sources('cadastre', 'map_editor')
      migrate(source_key_migration, :up)

      key = connection.columns(:laforge_data_sources).find { |column| column.name == 'key' }
      expect([key.type, key.null]).to eq([:string, false])
      expect(connection.indexes(:laforge_data_sources).map { |index| [index.columns, index.unique] }).to eq([[['key'], true]])
      expect(connection.select_values('SELECT `key` FROM laforge_data_sources ORDER BY id')).to eq(%w[cadastre map_editor])
    end
  end

  it 'needs the upgrade from 0.0.1.alpha first, as the precedence rules migration reads the sources\' name' do
    migrate(alpha_migration, :up)
    connection.execute("INSERT INTO laforge_data_sources (name, priority, created_at, updated_at) VALUES ('cadastre', 10, NOW(), NOW())")
    migrate(migration('source_key_migration', 'RenameNameToKeyOnLaforgeDataSources'), :up)

    expect { migrate(migration('precedence_rules_migration', 'MoveLaforgePrioritiesToPrecedenceRules'), :up) }.to raise_error(ActiveRecord::StatementInvalid, /Unknown column 'name'/)
  end

  it 'raises before creating anything when an entry has a priority below that of another source whose entry for the same record and attribute has none' do
    migrate(alpha_migration, :up)
    connection.execute("INSERT INTO laforge_data_sources (id, name, priority, created_at, updated_at) VALUES (1, 'Cadastre', 10, NOW(), NOW()), (2, 'Map Editor', 20, NOW(), NOW())")
    connection.execute(<<~SQL)
      INSERT INTO laforge_data_entries (record_type, record_id, attribute_name, source_id, value, priority, created_at, updated_at)
      VALUES ('Place', 1, 'name', 1, '"Harbor Building"', 15, NOW(), NOW()), ('Place', 1, 'name', 2, '"Harbour Building"', NULL, NOW(), NOW())
    SQL

    expect { migrate(migration('precedence_rules_migration', 'MoveLaforgePrioritiesToPrecedenceRules'), :up) }
      .to raise_error(/\(Place 1 name from source 1, below source 2\)/)
    expect(connection.table_exists?(:laforge_precedence_rules)).to be(false)
  end
end

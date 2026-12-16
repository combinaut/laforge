require 'spec_helper'

# Common ways of using LaForge to merge several data sources into one record, one group per intention. Association
# assignment by importers is in `association_importer_scenarios_spec.rb`.
describe 'Usage' do
  # Two importers and a map editor whose edits outrank both
  let!(:cadastre) { LaForge::DataSource.create!(key: 'cadastre', precedence: 31) }
  let!(:business_directory) { LaForge::DataSource.create!(key: 'business_directory', precedence: 32) }
  let!(:map_editor) { LaForge::DataSource.create!(key: 'map_editor', precedence: 33) }

  let(:record) { ActiveRecordMock.create!(name: 'Original', active: true, count: 1) }

  # A host model with a setter that is not a column, such as one that maintains an association from a single value
  let(:virtual_attribute_model) do
    Class.new(ActiveRecordMock) do
      attr_reader :phone_number

      def self.name = 'ActiveRecordMock'

      def phone_number=(number)
        @phone_number = number
      end
    end
  end

  # An importer records every attribute it assigns on its own source, forges once the row has been assigned, and saves
  # the record itself afterwards
  describe 'an importer recording each attribute it assigns' do
    it 'applies the value each attribute resolves to and persists the entries with the record' do
      record.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      record.record_data_entries({ name: 'From Map Editor' }, map_editor)
      record.forge
      record.save!

      expect(record.reload).to have_attributes(name: 'From Map Editor', count: 5)
      expect(record.data_entries.count).to eq(3)
    end

    it 'leaves attributes that have no entries as they are, such as columns the importer writes directly' do
      record.count = 9 # assigned directly by the importer, not recorded
      record.record_data_entries({ name: 'From Cadastre' }, cadastre)
      record.forge!

      expect(record.reload).to have_attributes(name: 'From Cadastre', count: 9)
    end

    it "resolves to a higher source's value over one the importer assigned and recorded in the same run" do
      # Assign, then record what was assigned, then forge
      record.record_data_entries({ name: 'From Map Editor' }, map_editor)
      record.save!
      record.name = 'From Cadastre'
      record.record_data_entries(record.slice(:name), cadastre)
      record.forge

      expect(record.name).to eq('From Map Editor')
    end

    it 'returns the value every recorded attribute resolves to, so changes can be tracked before saving' do
      record.record_data_entries({ name: 'From Cadastre', active: false }, cadastre)
      record.record_data_entries({ name: 'From Business Directory' }, business_directory)

      expect(record.forge_attributes).to eq('name' => 'From Business Directory', 'active' => false)
      expect(record.forge_diff).to eq('name' => ['Original', 'From Business Directory'], 'active' => [true, false])
    end

    it 'records and forges attributes that are setters rather than columns' do
      stub_const('PhoneRecord', virtual_attribute_model)
      phone_record = PhoneRecord.create!(name: 'Corner Café')

      phone_record.record_data_entries({ phone_number: '555-0100' }, cadastre)
      phone_record.forge

      expect(phone_record.phone_number).to eq('555-0100')
      expect(phone_record.forge_attributes).to include('phone_number' => '555-0100')
      expect(phone_record.forge_attributes.slice(*phone_record.attribute_names)).not_to include('phone_number')
    end

    it 'raises for an attribute the model cannot set, naming the call' do
      expect { record.record_data_entries({ nonexistent: 1 }, cadastre) }
        .to raise_error(LaForge::InvalidAttributeName, 'ActiveRecordMock#record_data_entries: ActiveRecordMock has no writer for nonexistent. Pass an attribute it has a writer for')
    end

    it 'raises for an association LaForge does not track, saying how to track it or save it outside LaForge' do
      expect { record.record_data_entries({ data_sources: [] }, cadastre) }
        .to raise_error(LaForge::InvalidAttributeName, 'ActiveRecordMock#record_data_entries: ActiveRecordMock#data_sources is an association LaForge does not track. Declare it with `laforged associations:`, or save it outside LaForge')
    end
  end

  # A map editor's edit is recorded on the highest-precedence source so it outranks importers and survives their later runs
  describe 'map editor overrides' do
    before do
      record.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      record.forge!
    end

    it 'applies only the overridden attribute when forging it alone' do
      record.record_data_entries({ count: 6 }, cadastre) # pending from elsewhere, must not be applied
      record.record_data_entry(:name, 'From Map Editor', map_editor)
      record.forge(attributes: :name)

      expect(record).to have_attributes(name: 'From Map Editor', count: 5)
      expect(record.reload.name).to eq('From Cadastre')
    end

    it 'persists the override and its value together' do
      record.record_data_entry(:name, 'From Map Editor', map_editor)
      record.forge!(attributes: :name)

      expect(record.reload.name).to eq('From Map Editor')
      expect(record.data_entries.with_source(map_editor).with_attribute(:name)).to exist
    end

    it 'keeps the override through later importer runs' do
      record.record_data_entry(:name, 'From Map Editor', map_editor)
      record.forge!(attributes: :name)

      record.reload.record_data_entries({ name: 'Changed In Cadastre' }, cadastre)
      record.forge!

      expect(record.reload.name).to eq('From Map Editor')
    end

    it "falls back to the importer's latest value when the override's entries are destroyed" do
      record.record_data_entry(:name, 'From Map Editor', map_editor)
      record.forge!(attributes: :name)
      record.reload.record_data_entries({ name: 'Changed In Cadastre' }, cadastre)
      record.forge!

      record.data_entries.with_source(map_editor).with_attribute(:name).destroy_all
      record.data_entries.reset
      record.forge!(attributes: :name)

      expect(record.reload.name).to eq('Changed In Cadastre')
    end

    it "falls back to the importer's value when the override is removed inside forge!" do
      record.record_data_entry(:name, 'From Map Editor', map_editor)
      record.forge!

      record.forge!(attributes: :name) { record.remove_data_entries(attribute_names: :name, sources: map_editor) }

      expect(record.reload.name).to eq('From Cadastre')
      expect(record.reload.tap(&:forge).name).to eq('From Cadastre') # and the next forge agrees
    end

    it 'keeps a value recorded again after an unsaved removal of its entry' do
      record.record_data_entry(:name, 'From Map Editor', map_editor)
      record.forge!

      record.remove_data_entries(attribute_names: :name, sources: map_editor)
      record.record_data_entry(:name, 'Renamed In Map Editor', map_editor)
      record.forge!

      expect(record.reload.name).to eq('Renamed In Map Editor')
      expect(record.data_entries.with_source(map_editor).with_attribute(:name)).to exist
    end

    it 'blanks the attribute when the editor records nil' do
      record.record_data_entry(:name, 'From Map Editor', map_editor)
      record.forge!

      record.record_data_entry(:name, nil, map_editor)
      record.forge!

      expect(record.reload.name).to be_nil
    end

    it 'answers whether an attribute is overridden by querying the entries' do
      record.record_data_entry(:name, 'From Map Editor', map_editor)
      record.save!

      expect(record.data_entries.with_source(map_editor.key).with_attribute(:name)).to exist
      expect(record.data_entries.with_source(map_editor.key).with_attribute(:count)).not_to exist
    end

    it 'raises when a source is looked up by a key that has no row, which callers guard against' do
      expect { record.data_entries.with_source('no_such_source').to_a }.to raise_error(LaForge::DataSource::Invalid)
      expect(LaForge::DataSource.exists?(key: 'no_such_source')).to be(false)
    end
  end

  # A value already applied to the record some other way, such as an approved suggested edit, is recorded and saved without
  # forging
  describe 'recording without forging' do
    it 'persists the entries and leaves the record as it is' do
      record.update!(name: 'Approved')
      record.record_data_entries({ name: record.read_attribute(:name) }, map_editor)
      record.save!

      expect(record.reload.name).to eq('Approved')
      expect(record.data_entries.sole).to have_attributes(attribute_name: 'name', value: 'Approved', source_id: map_editor.id)
    end

    it 'updates the existing entry when a value from the same source is recorded for the attribute again' do
      record.record_data_entries({ name: 'First' }, map_editor)
      record.save!
      record.reload.record_data_entries({ name: 'Second' }, map_editor)
      record.save!

      expect(record.data_entries.reload.map(&:value)).to eq(['Second'])
    end

    it 'applies the recorded value at the next forge by any importer' do
      record.record_data_entries({ name: 'Approved' }, map_editor)
      record.save!

      record.reload.record_data_entries({ name: 'From Cadastre' }, cadastre)
      record.forge!

      expect(record.reload.name).to eq('Approved')
    end
  end

  # A record's own precedence for an attribute and source outranks the model-wide and global rules, so a source can be
  # authoritative for some attributes of a record regardless of its global precedence
  describe 'per-record precedence' do
    it 'lets an entry outrank a higher-precedence source' do
      record.record_data_entries({ name: 'From Map Editor' }, map_editor)
      record.record_data_entries({ name: 'From Business Directory' }, business_directory, precedence: 100)
      record.forge!

      expect(record.reload.name).to eq('From Business Directory')
    end

    it 'keeps the custom precedence when a value from the same source is recorded for the attribute again without one' do
      record.record_data_entries({ name: 'From Map Editor' }, map_editor)
      record.record_data_entries({ name: 'From Business Directory' }, business_directory, precedence: 100)
      record.forge!

      record.reload.record_data_entries({ name: 'From Business Directory Again' }, business_directory)
      record.forge!

      expect(record.reload.name).to eq('From Business Directory Again')
    end

    it "sets one record's precedence for one attribute and source" do
      record.record_data_entries({ name: 'From Cadastre' }, cadastre)
      record.record_data_entries({ name: 'From Business Directory' }, business_directory)
      record.save!

      record.update_attribute_source_precedence(:name, cadastre, 100)
      record.reload.forge

      expect(record.name).to eq('From Cadastre')
    end

    it 'can be set before the source has an entry for the attribute, and applies once it has one' do
      record.update_attribute_source_precedence(:name, cadastre, 100)
      record.record_data_entries({ name: 'From Map Editor' }, map_editor)
      record.forge!

      record.reload.record_data_entries({ name: 'From Cadastre' }, cadastre)
      record.forge!

      expect(record.reload.name).to eq('From Cadastre')
    end

    it 'is saved with a new record when given while recording' do
      new_record = ActiveRecordMock.new(name: 'New')
      new_record.record_data_entries({ name: 'From Cadastre' }, cadastre, precedence: 100)
      new_record.forge!

      expect(new_record.reload.source_precedences).to eq('name' => { cadastre => 100 })
    end

    it "survives the source's entries being destroyed by an orphan sweep" do
      record.record_data_entries({ name: 'From Cadastre' }, cadastre, precedence: 100)
      record.record_data_entries({ name: 'From Map Editor' }, map_editor)
      record.forge!
      record.data_entries.with_source(cadastre).destroy_all

      record.reload.record_data_entries({ name: 'Back In Cadastre' }, cadastre)
      record.forge!

      expect(record.reload.name).to eq('Back In Cadastre')
    end

    it 'is removed by recording again with a nil precedence' do
      record.record_data_entries({ name: 'From Cadastre' }, cadastre, precedence: 100)
      record.record_data_entries({ name: 'From Map Editor' }, map_editor)
      record.forge!

      record.reload.record_data_entries({ name: 'From Cadastre' }, cadastre, precedence: nil)
      record.forge!

      expect(record.reload.name).to eq('From Map Editor')
      expect(record.source_precedences).to be_empty
    end
  end

  # An importer wraps its run in `LaForge.with_precedence_cache` so that forging each row doesn't read the global and
  # model-wide rules again
  describe 'caching precedence for an import run' do
    let(:records) { Array.new(3) { |index| ActiveRecordMock.create!(name: "Row #{index}") } }

    def rule_queries(&block)
      queries = []
      counter = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?('laforge_precedence_rules') && !payload[:sql].match?(/\A\s*(INSERT|UPDATE|DELETE)/i) }
      ActiveSupport::Notifications.subscribed(counter, 'sql.active_record', &block)
      queries
    end

    def import(rows)
      rows.each do |row|
        label = "Row #{records.index(row)}"
        row.record_data_entries({ name: "#{label} From Cadastre" }, cadastre)
        row.record_data_entries({ name: "#{label} From Business Directory" }, business_directory)
        row.forge!
      end
    end

    it 'reads the global and model-wide rules once for the whole run' do
      records
      cached = rule_queries { LaForge.with_precedence_cache { import(records) } }
      uncached = rule_queries { import(records.map(&:reload)) }

      expect(cached.grep(/record_type`? = ''/).size).to eq(1)
      expect(uncached.grep(/record_type`? = ''/).size).to eq(records.size)
    end

    it 'sees precedence changed through LaForge during the run' do
      LaForge.with_precedence_cache do
        import(records.first(1))
        ActiveRecordMock.update_attribute_source_precedence(:name, cadastre, 100)
        import(records.last(1))
      end

      expect(records.first.reload.name).to eq('Row 0 From Business Directory')
      expect(records.last.reload.name).to eq('Row 2 From Cadastre')
    end

    it 'does not see precedence changed outside LaForge until the run ends' do
      LaForge.with_precedence_cache do
        import(records.first(1))
        LaForge::PrecedenceRule.where(source_id: cadastre.id).update_all(precedence: 100) # e.g. by SQL from another process
        import(records.last(1))
      end
      import(records.first(1).map(&:reload))

      expect(records.last.reload.name).to eq('Row 2 From Business Directory')
      expect(records.first.reload.name).to eq('Row 0 From Cadastre')
    end
  end

  # A page that lists every field of a record calls `precedence_order` once a field inside `LaForge.with_precedence_cache`
  describe 'caching the precedence order' do
    before { record.update_source_precedence(cadastre, 1) }

    def queries(&block)
      list = []
      ActiveSupport::Notifications.subscribed(->(*, payload) { list << payload[:sql] unless payload[:name] == 'SCHEMA' }, 'sql.active_record', &block)
      list
    end

    def source_queries(&block) = queries(&block).grep(/FROM `?laforge_data_sources`?/)

    def ranked(order) = order.map { |item| item.values_at(:source, :level, :precedence) }

    # Each form of the call, on the record and on the model
    def each_order(record)
      [
        record.precedence_order, record.precedence_order(attribute: :name), record.precedence_order(attribute: :name, include_inactive: true),
        ActiveRecordMock.precedence_order, ActiveRecordMock.precedence_order(attribute: :name), ActiveRecordMock.precedence_order(attribute: :name, include_inactive: true)
      ]
    end

    it 'reads the sources and rules once, however many times each form is called' do
      record.reload
      LaForge.with_precedence_cache do
        first = queries { each_order(record) }
        repeated = queries { 5.times { each_order(record) } }

        expect(first).not_to be_empty
        expect(repeated).to be_empty
      end
    end

    it 'reads the sources at each call outside the block' do
      record.reload
      expect(source_queries { 5.times { each_order(record) } }.size).to eq(5 * 6)
    end

    it 'returns what it returns outside the block' do
      uncached = each_order(record.reload).map { |order| ranked(order) }
      cached = LaForge.with_precedence_cache { 2.times.map { each_order(record).map { |order| ranked(order) } } }

      expect(cached).to eq([uncached, uncached])
    end

    it 'sees a source deactivated, given another precedence or another key through LaForge inside the block' do
      LaForge.with_precedence_cache do
        record.precedence_order(attribute: :name)
        ActiveRecordMock.precedence_order(attribute: :name)

        map_editor.update!(active: false)
        expect(record.precedence_order(attribute: :name).map { |item| item[:source] }).to eq([cadastre, business_directory])
        expect(ActiveRecordMock.precedence_order(attribute: :name, include_inactive: true).first[:source]).to have_attributes(key: 'map_editor', active: false)

        business_directory.update!(precedence: 40)
        expect(ranked(ActiveRecordMock.precedence_order(attribute: :name))).to eq([[business_directory, :global, 40], [cadastre, :global, 31]])

        cadastre.update!(key: 'national_cadastre')
        expect(record.precedence_order(attribute: :name).first[:source].key).to eq('national_cadastre')
      end
    end

    # A regression guard: the source's global rule clears the cache whether or not the sources are cached
    it 'sees a source created inside the block' do
      LaForge.with_precedence_cache do
        record.precedence_order(attribute: :name)
        geocoder = LaForge::DataSource.create!(key: 'geocoder', precedence: 50)

        expect(record.precedence_order(attribute: :name).map { |item| item[:source] }).to eq([cadastre, geocoder, map_editor, business_directory])
      end
    end

    it 'does not see a source changed outside LaForge until the block ends' do
      LaForge.with_precedence_cache do
        ActiveRecordMock.precedence_order(attribute: :name)
        LaForge::DataSource.where(id: map_editor.id).update_all(active: false) # e.g. by SQL from another process

        expect(ActiveRecordMock.precedence_order(attribute: :name).first[:source]).to eq(map_editor)
      end
      expect(ActiveRecordMock.precedence_order(attribute: :name).first[:source]).to eq(business_directory)
    end

    it 'sees a source saved without a precedence inside the block' do
      LaForge.with_precedence_cache do
        record.precedence_order(attribute: :name)
        geocoder = LaForge::DataSource.new(key: 'geocoder')
        geocoder.save(validate: false) # no global rule is saved, so nothing else clears the cache

        expect(ranked(record.precedence_order(attribute: :name)).last).to eq([geocoder, nil, nil])
      end
    end

    it 'forgets a change to a source made in a transaction that rolls back' do
      LaForge.with_precedence_cache do
        ActiveRecord::Base.transaction(requires_new: true) do
          cadastre.update!(key: 'national_cadastre')
          expect(record.precedence_order(attribute: :name).first[:source].key).to eq('national_cadastre')
          raise ActiveRecord::Rollback
        end

        expect(record.precedence_order(attribute: :name).first[:source].key).to eq('cadastre')
      end
    end

    it "keeps the cached rules when a source's key changes, so forging reads them no more" do
      other = ActiveRecordMock.create!(name: 'Other')
      rule_reads = []
      LaForge.with_precedence_cache do
        record.reload.forge
        cadastre.update!(key: 'national_cadastre')
        other.reload
        ActiveSupport::Notifications.subscribed(->(*, payload) { rule_reads << payload[:sql] if payload[:sql].match?(/\A\s*SELECT.*laforge_precedence_rules.*record_type`? = ''/m) }, 'sql.active_record') do
          other.forge
        end
      end

      expect(rule_reads).to be_empty
    end

    it "ranks only a scoped call's sources, and caches the unscoped list for every other call" do
      LaForge.with_precedence_cache do
        scoped = LaForge::DataSource.where(key: 'cadastre').scoping { record.precedence_order(attribute: :name) }

        expect(scoped.map { |item| item[:source] }).to eq([cadastre])
        expect(record.precedence_order(attribute: :name).map { |item| item[:source] }).to eq([cadastre, map_editor, business_directory])
        expect(LaForge::DataSource.where(key: 'map_editor').scoping { ActiveRecordMock.precedence_order(attribute: :name) }.map { |item| item[:source] }).to eq([map_editor])
      end
    end

    it 'returns sources that a change made in memory to one returned earlier does not reach' do
      LaForge.with_precedence_cache do
        ActiveRecordMock.precedence_order(attribute: :name).first[:source].key = 'changed_in_memory'

        expect(ActiveRecordMock.precedence_order(attribute: :name).first[:source].key).to eq('map_editor')
      end
    end
  end

  describe 'model-wide precedence' do
    before do
      record.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      record.record_data_entries({ name: 'From Business Directory', count: 7 }, business_directory)
      record.save!
    end

    it 'ranks a source for one attribute on every record of the model' do
      ActiveRecordMock.update_attribute_source_precedence(:count, cadastre, 100)
      record.reload.forge

      expect(record).to have_attributes(name: 'From Business Directory', count: 5)
    end

    it 'ranks a source for every attribute on every record of the model' do
      ActiveRecordMock.update_source_precedence(cadastre, 100)
      record.reload.forge

      expect(record).to have_attributes(name: 'From Cadastre', count: 5)
    end

    it "gives way to a record's own precedence" do
      ActiveRecordMock.update_source_precedence(cadastre, 100)
      record.update_attribute_source_precedence(:name, business_directory, 200)
      record.reload.forge

      expect(record).to have_attributes(name: 'From Business Directory', count: 5)
    end

    it 'lists the rules and removes them with a nil precedence' do
      ActiveRecordMock.update_attribute_source_precedence(:count, cadastre, 100)
      expect(ActiveRecordMock.source_precedences).to eq('count' => { cadastre => 100 })

      ActiveRecordMock.update_attribute_source_precedence(:count, cadastre, nil)
      expect(ActiveRecordMock.source_precedences).to be_empty
    end
  end

  describe 'a source that stops providing a record' do
    before do
      record.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      record.record_data_entries({ name: 'From Business Directory', count: 7, active: false }, business_directory)
      record.forge!
    end

    it 'blanks the attributes the source was providing by recording nil, even where a lower source has a value' do
      record.record_data_entries({ name: nil, count: nil }, business_directory)
      record.forge!

      expect(record.reload).to have_attributes(name: nil, count: nil, active: false)
    end

    it "keeps a higher source's value while blanking the source's own" do
      record.record_data_entries({ name: 'From Map Editor' }, map_editor)
      record.forge!

      record.record_data_entries({ name: nil, count: nil }, business_directory)
      record.forge!

      expect(record.reload).to have_attributes(name: 'From Map Editor', count: nil)
    end

    it 'falls back to the lower source when the entries are removed, and keeps the value no other source has' do
      record.forge! { record.remove_data_entries(attribute_names: %i[name count active], sources: business_directory) }

      expect(record.reload).to have_attributes(name: 'From Cadastre', count: 5, active: false)
      expect(record.data_entries.with_source(business_directory)).not_to exist
      expect(record.tap(&:forge)).to have_attributes(name: 'From Cadastre', count: 5, active: false) # and the next forge agrees
    end

    it 'deletes entries without changing the attribute when they are removed outside forge and the record saved' do
      record.remove_data_entries(attribute_names: :active, sources: business_directory)
      record.update!(count: 0)

      expect(record.reload).to have_attributes(active: false, count: 0)
      expect(record.data_entries.with_source(business_directory).with_attribute(:active)).not_to exist
    end

    it 'tells whether any other source still has entries on the record, to decide whether to orphan it' do
      expect(record.data_entries.without_source('business_directory')).not_to be_empty

      record.data_entries.with_source(cadastre).destroy_all
      expect(record.data_entries.without_source('business_directory')).to be_empty
    end
  end

  # When an import no longer includes a record, drop the importer's entries and orphan the record unless a source other
  # than a neutral one still has entries on it
  describe 'an import orphan sweep' do
    let!(:geocoder) { LaForge::DataSource.create!(key: 'geocoder', precedence: 34) }

    before do
      record.record_data_entries({ name: 'From Cadastre' }, cadastre)
      record.record_data_entries({ active: false }, geocoder)
      record.save!
    end

    def still_claimed?(record, source, neutral_sources)
      neutral_ids = LaForge::DataSource.where(key: neutral_sources).pluck(:id)
      record.data_entries.with_source(source).destroy_all
      record.data_entries.without_source(source).where.not(source_id: neutral_ids).exists?
    end

    it 'counts entries from any other source as a claim that the record exists' do
      expect(still_claimed?(record, cadastre.key, [])).to be(true)
    end

    it 'ignores sources that only provide attribute values' do
      expect(still_claimed?(record, cadastre.key, ['geocoder'])).to be(false)
      expect(record.data_entries.reload.map(&:source)).to eq([geocoder])
    end

    it 'does not change the record, which keeps its values until it is next forged' do
      still_claimed?(record, cadastre.key, [])

      expect(record.reload.name).to eq('Original')
    end
  end

  describe 'inspecting where values came from' do
    before do
      record.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      record.record_data_entries({ name: 'From Business Directory' }, business_directory, precedence: 100)
      record.save!
    end

    it "orders an attribute's entries by the precedence that decides them" do
      entries = record.data_entries.includes(:source).group_by(&:attribute_name)['name'].sort_by(&:effective_precedence).reverse

      expect(entries.map { |entry| [entry.source.key, entry.effective_precedence] }).to eq([['business_directory', 100], ['cadastre', 31]])
    end

    it 'ranks by precedence rules changed since the last forge once the record is reloaded' do
      record.update_attribute_source_precedence(:name, business_directory, nil)
      record.forge
      ActiveRecordMock.update_attribute_source_precedence(:name, cadastre, 200)
      record.reload

      entries = LaForge::DataEntry.in_precedence_order(record.data_entries.to_a, record: record)
      expect(entries.find { |entry| entry.attribute_name == 'name' }.source).to eq(cadastre)
    end

    it 'lists the sources a record or one attribute has entries from' do
      expect(record.data_source_keys).to contain_exactly('cadastre', 'business_directory')
      expect(record.data_source_keys(attributes: :count)).to eq(['cadastre'])
      expect(record.data_source?(business_directory)).to be(true)
      expect(record.data_source?(map_editor)).to be(false)
    end

    it 'finds records by source' do
      other = ActiveRecordMock.create!(name: 'Other')
      other.record_data_entries({ name: 'Other' }, map_editor)
      other.save!

      expect(ActiveRecordMock.with_source(business_directory)).to eq([record])
      expect(ActiveRecordMock.with_attribute_with_source(:name, map_editor)).to eq([other])
    end
  end

  # A screen showing which source each value comes from
  describe 'the resolved entry of an attribute' do
    include ActiveSupport::Testing::TimeHelpers

    before do
      record.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      record.record_data_entries({ name: 'From Business Directory' }, business_directory)
    end

    it 'returns the entry forging takes, unsaved ones included, and its source' do
      expect(record.resolved_entry(:name)).to have_attributes(value: 'From Business Directory', source: business_directory, new_record?: true)
      expect(record.resolved_source(:name)).to eq(business_directory)
      expect(record.resolved_source(:count)).to eq(cadastre)
    end

    it 'returns the resolved entry of every attribute a source provides, or of the given attributes' do
      expect(record.resolved_entries.transform_values(&:value)).to eq('name' => 'From Business Directory', 'count' => 5)
      expect(record.resolved_entries(attributes: %i[count active])).to match('count' => have_attributes(source: cadastre), 'active' => nil)
    end

    it 'returns nil for an attribute no source provides' do
      expect(record.resolved_entry(:active)).to be_nil
      expect(record.resolved_source(:active)).to be_nil
    end

    it "ranks by the record's own rules, unsaved ones included" do
      record.update_precedence_order([cadastre], attribute: :name)

      expect(record.resolved_source(:name)).to eq(cadastre)
    end

    it 'leaves out expired entries, entries marked for destruction and the entries of inactive sources, as a forge does' do
      record.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor, expires_at: 1.week.from_now)
      record.save!
      expect(record.resolved_source(:name)).to eq(map_editor)

      travel 8.days do
        expect(record.resolved_source(:name)).to eq(business_directory)
        record.remove_data_entries(attribute_names: :name, sources: business_directory)
        expect(record.resolved_source(:name)).to eq(cadastre)
        cadastre.update!(active: false)
        expect(record.resolved_entry(:name)).to be_nil
      end
    end

    it "returns the entry of the source that decided the group for an attribute in a group, which is nil when that source has none" do
      grouped_model = Class.new(ActiveRecordMock) do
        def self.name = 'ActiveRecordMock'

        laforged attribute_groups: { listing: %i[name count] }
      end
      grouped = grouped_model.create!(name: 'Original')
      grouped.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      LaForge::DataEntry.create!(record: grouped, source: map_editor, attribute_name: 'name', value: 'From Map Editor') # recorded before the group was declared
      grouped.save!
      grouped.reload

      expect(grouped.resolved_entry(:name)).to have_attributes(value: 'From Map Editor')
      expect(grouped.resolved_entry(:count)).to be_nil
      expect(grouped.resolved_source(:count)).to eq(map_editor)
      expect(grouped.resolved_entries).to match('name' => have_attributes(value: 'From Map Editor'), 'count' => nil)
      expect(grouped.forge_attributes).to include('name' => 'From Map Editor', 'count' => nil)
    end
  end

  # Data migrations that delete a source's entries so that a value written to the column directly, or another source's
  # value, is not overwritten by the next forge
  describe "deleting a source's entries outside an import" do
    before do
      record.record_data_entries({ name: 'From Business Directory', count: 7 }, business_directory)
      record.record_data_entries({ name: 'From Cadastre' }, cadastre)
      record.forge!
    end

    it 'keeps applying stored entries at every forge until they are deleted' do
      record.update!(name: 'Written Directly')
      record.reload.forge!

      expect(record.reload.name).to eq('From Business Directory')
    end

    it 'lets a directly written value survive later forges once every entry for the attribute is deleted' do
      LaForge::DataEntry.where(record_type: 'ActiveRecordMock', record_id: record.id, attribute_name: 'count').delete_all
      record.update!(count: 0)
      record.reload.forge!

      expect(record.reload.count).to eq(0)
    end

    it "resolves to the next source's value once the outranking source's entries are deleted" do
      LaForge::DataEntry.with_source('business_directory').where(record_type: 'ActiveRecordMock', record_id: record.id, attribute_name: 'name').delete_all
      record.reload.forge!

      expect(record.reload.name).to eq('From Cadastre')
    end

    it 'finds every record with an entry from a source for an attribute in one query' do
      ids = LaForge::DataEntry.with_source(business_directory.key).with_attribute(:count).where(record_type: 'ActiveRecordMock').distinct.pluck(:record_id)

      expect(ids).to eq([record.id])
    end
  end

  # A belongs_to association is recorded by passing the record, or nil. It is stored as the foreign key, and as the
  # type too when polymorphic, so the link resolves across sources like any attribute and its entries tell which source
  # set it.
  describe 'a belongs_to association' do
    let(:parent) { ActiveRecordMock.create!(name: 'Parent') }
    let(:other_parent) { ActiveRecordMock.create!(name: 'Other Parent') }

    it 'records the foreign key and forges the association from the highest-ranked source' do
      record.record_data_entries({ parent: parent }, cadastre)
      record.record_data_entries({ parent: other_parent }, business_directory)
      record.forge!

      expect(record.reload.parent).to eq(other_parent)
      expect(record.data_entries.map(&:attribute_name).uniq).to eq(['parent_id'])
    end

    it 'records the type of a polymorphic association too' do
      record.record_data_entries({ subject: parent }, cadastre)
      record.forge!

      expect(record.reload.subject).to eq(parent)
      expect(record.data_entries.to_h { |entry| [entry.attribute_name, entry.value] }).to eq('subject_id' => parent.id, 'subject_type' => 'ActiveRecordMock')
    end

    it "records the key a polymorphic association's `primary_key:` names" do
      stub_const('CountedMock', Class.new(ActiveRecord::Base))
      CountedMock.table_name = 'active_record_mocks'
      CountedMock.belongs_to :subject, polymorphic: true, primary_key: :count, optional: true
      CountedMock.laforged
      counted = CountedMock.create!(name: 'Counted')
      parent.update!(count: 9_041)

      counted.record_data_entries({ subject: parent }, cadastre)
      counted.forge!

      expect(counted.data_entries.to_h { |entry| [entry.attribute_name, entry.value] }).to eq('subject_id' => 9_041, 'subject_type' => 'ActiveRecordMock')
      expect(counted.reload.subject).to eq(parent)
    end

    it 'clears the association when the highest-ranked source provides nil' do
      record.record_data_entries({ parent: parent }, cadastre)
      record.record_data_entries({ parent: nil }, business_directory)
      record.forge!

      expect(record.reload.parent).to be_nil
    end

    it 'raises for a record of the wrong class or one that is not saved' do
      expect { record.record_data_entries({ parent: LaForge::DataSource.first }, cadastre) }.to raise_error(LaForge::InvalidValue)
      expect { record.record_data_entries({ parent: ActiveRecordMock.new }, cadastre) }.to raise_error(LaForge::InvalidValue)
    end

    it 'tells whether the current link was set by an importer rather than an editor' do
      record.record_data_entries({ parent: parent }, cadastre)
      record.forge!

      importer_set_it = record.data_entries.with_attribute(:parent_id).where.not(source_id: map_editor.id).any? { |entry| entry.value == record.parent_id }
      expect(importer_set_it).to be(true)
    end

    it 'moves the link by replacing every other source entry for it with one from the source taking ownership' do
      record.record_data_entries({ parent: parent }, cadastre)
      record.record_data_entries({ parent: other_parent }, map_editor)
      record.forge!

      LaForge::DataEntry.where(record: record, attribute_name: 'parent_id').where.not(source_id: business_directory.id).delete_all
      record.reload.record_data_entries({ parent: parent }, business_directory)
      record.forge!

      expect(record.reload.parent).to eq(parent)
      expect(record.data_entries.map(&:source)).to eq([business_directory])
    end
  end

  describe 'values that cannot be stored' do
    it 'raises for a value that would not survive being stored as JSON, such as an object' do
      expect { record.record_data_entries({ name: Object.new }, cadastre) }.to raise_error(LaForge::InvalidValue)
      expect { record.record_data_entries({ name: { 'nested' => [Object.new] } }, cadastre) }.to raise_error(LaForge::InvalidValue)
    end

    it 'accepts strings, numbers, booleans, dates, nil, and arrays and hashes of those' do
      expect { record.record_data_entries({ name: 'Name', count: 1, active: false }, cadastre) }.not_to raise_error
      expect(LaForge::DataEntry.storable?([1, 'a', nil, { 'at' => Date.new(2026, 1, 1) }])).to be(true)
    end
  end

  describe 'forging a new record' do
    it 'inserts the forged values rather than the column defaults' do
      new_record = ActiveRecordMock.new(name: 'New')
      new_record.record_data_entries({ active: false }, business_directory)
      new_record.forge!

      expect(new_record.reload.active).to be(false)
      expect(new_record.data_entries.count).to eq(1)
    end

    it 'discards entries that were recorded and forged but not saved when the record is reloaded' do
      record.record_data_entries({ name: 'From Business Directory' }, business_directory)
      record.forge
      record.reload

      expect(record.name).to eq('Original')
      expect(record.data_entries).to be_empty
    end
  end

  # Attributes that must come from one source together, such as the lines of an address
  describe 'attribute groups' do
    let(:grouped_model) do
      Class.new(ActiveRecordMock) do
        def self.name = 'ActiveRecordMock'

        laforged attribute_groups: { listing: %i[name count] }
      end
    end
    let(:grouped) { grouped_model.create!(name: 'Original', count: 1) }

    it 'takes every attribute of the group from the source that ranks highest for any of them' do
      grouped.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      grouped.record_data_entries({ name: 'From Map Editor', count: nil }, map_editor)
      grouped.forge!

      expect(grouped.reload).to have_attributes(name: 'From Map Editor', count: nil)
    end

    it "blanks an attribute the group's highest-ranked source has no entry for" do
      grouped.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      LaForge::DataEntry.create!(record: grouped, source: map_editor, attribute_name: 'name', value: 'From Map Editor') # recorded before the group was declared
      grouped.reload.forge!

      expect(grouped.reload).to have_attributes(name: 'From Map Editor', count: nil)
    end

    it 'raises when a source provides part of a group, naming what is missing' do
      expect { grouped.record_data_entries({ name: 'From Cadastre' }, cadastre) }
        .to raise_error(ArgumentError, /name, count are attribute group listing, which a source provides together \(missing: count\)/)
      expect { grouped.record_data_entry(:count, 5, cadastre) }.to raise_error(ArgumentError, /missing: name/)
    end

    it 'ranks the group by rules set on the group, and raises for a rule on one of its attributes' do
      grouped.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      grouped.record_data_entries({ name: 'From Map Editor', count: 7 }, map_editor)
      grouped.update_attribute_source_precedence(:listing, cadastre, 1)
      grouped.forge!

      expect(grouped.reload).to have_attributes(name: 'From Cadastre', count: 5)
      expect { grouped.update_attribute_source_precedence(:count, cadastre, 1) }.to raise_error(ArgumentError, /ActiveRecordMock#count is in attribute group listing, which is ranked as a whole; set the precedence on listing/)
      expect { grouped_model.update_attribute_source_precedence(:name, cadastre, 1) }.to raise_error(ArgumentError, /set the precedence on listing/)
    end

    it 'gives a precedence passed while recording to the group' do
      grouped.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre, precedence: 1)
      grouped.record_data_entries({ name: 'From Map Editor', count: 7 }, map_editor)
      grouped.forge!

      expect(grouped.reload).to have_attributes(name: 'From Cadastre', count: 5)
      expect(grouped.source_precedences).to eq('listing' => { cadastre => 1 })
    end

    it 'removes and forges the whole group when given one of its attributes' do
      grouped.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      grouped.record_data_entries({ name: 'From Map Editor', count: 7 }, map_editor)
      grouped.save!

      expect(grouped.forge_attributes(attributes: :name)).to eq('name' => 'From Map Editor', 'count' => 7)
      grouped.remove_data_entries(attribute_names: :name, sources: map_editor)
      grouped.save!

      expect(grouped.reload.data_entries.map(&:source)).to all(eq(cadastre))
    end

    it 'raises for a group it cannot use, saying why' do
      declare = ->(groups) { Class.new(ActiveRecordMock) { def self.name = 'ActiveRecordMock' }.laforged(attribute_groups: groups) }

      expect { declare.(listing: %i[name]) }.to raise_error(ArgumentError, /attribute group listing names 1 attribute; a group needs at least two/)
      expect { declare.(listing: %i[name count], tally: %i[count active]) }.to raise_error(ArgumentError, /ActiveRecordMock#count is in attribute groups listing and tally/)
      expect { declare.(name: %i[name count]) }.to raise_error(ArgumentError, /attribute group name is named like one of its attributes/)
    end
  end

  # A source the host stops using. Its values stop counting from each record's next forge, and its entries are kept.
  describe 'an inactive source' do
    before do
      record.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      record.record_data_entries({ name: 'From Map Editor', count: 9 }, map_editor)
      record.forge!
    end

    context 'in a precedence order' do
      let(:ours) { [cadastre, business_directory, map_editor] }

      # The order's [source, level, precedence] for the sources of this spec, leaving out any other sources in the table
      def ranked(order, sources = ours) = order.filter_map { |item| item.values_at(:source, :level, :precedence) if sources.include?(item[:source]) }

      # Gives `source` a rule of `precedence` for the name at `level`, or leaves it its global precedence at :global
      def rule_at(level, source, precedence)
        case level
        when :record_attribute then record.update_attribute_source_precedence(:name, source, precedence)
        when :record then record.update_source_precedence(source, precedence)
        when :model_attribute then ActiveRecordMock.update_attribute_source_precedence(:name, source, precedence)
        when :model then ActiveRecordMock.update_source_precedence(source, precedence)
        end
      end

      %i[record_attribute record model_attribute model global].each do |level|
        it "lists it with include_inactive: where it would rank if active, at its #{level} rule, and leaves it out without" do
          rule_at(level, cadastre, 1)
          ActiveRecordMock.update_attribute_source_precedence(:name, business_directory, 2) unless level == :model_attribute
          cadastre.update!(active: false)

          inactive = ranked(record.precedence_order(attribute: :name, include_inactive: true))
          expect(inactive.assoc(cadastre)).to eq([cadastre, level, level == :global ? 31 : 1])
          expect(ranked(record.precedence_order(attribute: :name))).to eq(inactive - [inactive.assoc(cadastre)])

          cadastre.update!(active: true)
          expect(ranked(record.precedence_order(attribute: :name))).to eq(inactive)
        end
      end

      it "lists a source with a rule for every attribute of the record at the :record level, in the order for every attribute and for one" do
        record.update_source_precedence(cadastre, 1)
        cadastre.update!(active: false)

        expect(ranked(record.precedence_order(include_inactive: true)).first).to eq([cadastre, :record, 1])
        expect(ranked(record.precedence_order(attribute: :name, include_inactive: true)).first).to eq([cadastre, :record, 1])
        expect(ranked(record.precedence_order).map(&:first)).to eq([map_editor, business_directory])
        expect(record.forge_attributes).to include('name' => 'From Map Editor')
      end

      it "lists it in the model's order with include_inactive:" do
        ActiveRecordMock.update_precedence_order([cadastre], attribute: :name)
        cadastre.update!(active: false)

        expect(ranked(ActiveRecordMock.precedence_order(attribute: :name, include_inactive: true))).to eq([[cadastre, :model_attribute, 1], [map_editor, :global, 33], [business_directory, :global, 32]])
        expect(ranked(ActiveRecordMock.precedence_order(attribute: :name))).to eq([[map_editor, :global, 33], [business_directory, :global, 32]])
      end

      it 'breaks ties by source id, active or not, after every source with a rule' do
        no_precedence = Array.new(3) { |index| LaForge::DataSource.create!(key: "unranked_#{index}", precedence: 40 + index) }
        LaForge::PrecedenceRule.global.where(source_id: no_precedence).delete_all # as for a source whose global precedence was never set
        no_precedence.values_at(0, 2).each { |source| source.update!(active: false) }

        expect(ranked(record.precedence_order(attribute: :name, include_inactive: true), ours + no_precedence))
          .to eq([[map_editor, :global, 33], [business_directory, :global, 32], [cadastre, :global, 31], *no_precedence.map { |source| [source, nil, nil] }])
        expect(ranked(record.precedence_order(attribute: :name), ours + no_precedence).last).to eq([no_precedence[1], nil, nil])
      end
    end

    it "falls back to the next source, and keeps a value no other source has, once the record is forged again" do
      record.update!(active: false)
      record.record_data_entries({ active: true }, map_editor) # an attribute only the map editor provides
      record.forge!
      map_editor.update!(active: false)

      expect(record.reload).to have_attributes(name: 'From Map Editor', count: 9, active: true) # nothing changes until the next forge
      record.forge!
      expect(record.reload).to have_attributes(name: 'From Cadastre', count: 5, active: true)
    end

    it 'keeps its entries and still records, so activating it again restores what it says' do
      map_editor.update!(active: false)
      record.reload.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor)
      record.forge!
      expect(record.reload.name).to eq('From Cadastre')

      map_editor.update!(active: true)
      record.forge!
      expect(record.reload.name).to eq('Renamed in the Map Editor')
    end

    it 'is seen as active again inside a precedence cache once deactivating it rolls back' do
      LaForge.with_precedence_cache do
        ActiveRecord::Base.transaction do
          map_editor.update!(active: false)
          record.reload.forge
          raise ActiveRecord::Rollback
        end
        record.reload.forge
        expect(record.name).to eq('From Map Editor')
      end
    end

    it 'is seen by a forge inside a precedence cache once it changes there' do
      LaForge.with_precedence_cache do
        record.reload.forge!
        map_editor.update!(active: false)
        record.reload.forge!
      end

      expect(record.reload.name).to eq('From Cadastre')
    end
  end

  # What would be forged without one source, such as the import value an edit replaced
  describe 'forging without a source' do
    it 'leaves out the given sources' do
      record.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      record.record_data_entries({ name: 'From Map Editor' }, map_editor)

      expect(record.forge_attributes(attributes: :name, except_sources: map_editor)).to eq('name' => 'From Cadastre')
      expect(record.forge_attributes(except_sources: [map_editor, cadastre])).to eq({})
    end
  end

  # A host following what sources say, such as to notice that an import changed a value an editor replaced
  describe 'following changes to entries' do
    let(:events) { [] }

    around do |example|
      subscription = ActiveSupport::Notifications.subscribe(LaForge::DataEntry::CHANGED) { |*, payload| events << payload.except(:entry) }
      example.run
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it 'publishes an entry saved with a new or changed value, and an entry destroyed' do
      record.record_data_entries({ name: 'From Cadastre' }, cadastre)
      record.save!
      record.record_data_entries({ name: 'From Cadastre' }, cadastre) # the same value
      record.save!
      record.record_data_entries({ name: 'Renamed' }, cadastre)
      record.save!
      record.remove_data_entries(sources: cadastre)
      record.save!

      expected = { record_type: 'ActiveRecordMock', record_id: record.id, attribute_name: 'name', source_id: cadastre.id, expires_at: nil, expires_on_source_id: nil, expires_when: 'changes' }
      expect(events).to eq([
        expected.merge(value_was: nil, value: 'From Cadastre', destroyed: false),
        expected.merge(value_was: 'From Cadastre', value: 'Renamed', destroyed: false),
        expected.merge(value_was: 'Renamed', value: nil, destroyed: true)
      ])
    end

    it 'publishes the values as they were saved, even when one is changed in place before the commit' do
      ActiveRecord::Base.transaction do
        record.record_data_entries({ name: ['From Cadastre'] }, cadastre)
        record.save!
        record.data_entries.sole.value << 'changed in place'
      end

      expect(events.map { |event| event[:value] }).to eq([['From Cadastre']])
    end

    it 'publishes once the write is committed, at once outside a transaction, and nothing for a write that rolls back' do
      record.record_data_entries({ name: 'From Cadastre' }, cadastre)
      record.save! # no explicit transaction
      expect(events.map { |event| event[:value] }).to eq(['From Cadastre'])

      ActiveRecord::Base.transaction do
        record.record_data_entries({ name: 'Renamed' }, cadastre)
        record.save!
        expect(events.size).to eq(1) # not committed yet
      end
      expect(events.map { |event| event[:value] }).to eq(['From Cadastre', 'Renamed'])

      ActiveRecord::Base.transaction do
        record.record_data_entries({ name: 'Renamed again' }, cadastre)
        record.forge!
        raise ActiveRecord::Rollback
      end
      expect(events.size).to eq(2)
    end
  end

  # The order of sources at each level, as a settings screen sets it, with LaForge choosing the numbers
  describe 'precedence orders' do
    before do
      record.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      record.record_data_entries({ name: 'From Business Directory', count: 7 }, business_directory)
      record.record_data_entries({ name: 'From Map Editor', count: 9 }, map_editor)
      record.save!
    end

    it "sets one record's order for an attribute, saved with the record, ranking the sources it leaves out below" do
      record.update_precedence_order([cadastre], attribute: :name)
      expect(record.precedence_rules.select(&:new_record?).size).to eq(1)
      record.forge!

      expect(record.reload).to have_attributes(name: 'From Cadastre', count: 9)
      expect(record.precedence_order(attribute: :name).map { |item| item.values_at(:source, :level, :precedence) }.first(3))
        .to eq([[cadastre, :record_attribute, 1], [map_editor, :global, 33], [business_directory, :global, 32]])
    end

    it 'replaces the order at that level, and removes it given nil' do
      record.update_precedence_order([cadastre, business_directory], attribute: :name)
      record.update_precedence_order([business_directory], attribute: :name)
      record.forge!
      expect(record.reload.name).to eq('From Business Directory')
      expect(record.source_precedences).to eq('name' => { business_directory => 1 })

      record.update_precedence_order(nil, attribute: :name)
      record.forge!
      expect(record.reload.name).to eq('From Map Editor')
    end

    it 'ranks a source added later below an order set at a more specific level, whatever its global precedence' do
      record.update_precedence_order([business_directory, cadastre], attribute: :name)
      record.forge!
      geocoder = LaForge::DataSource.create!(key: 'geocoder', precedence: 1000)
      record.reload.record_data_entries({ name: 'From Geocoder' }, geocoder)
      record.forge!

      expect(record.reload.name).to eq('From Business Directory')
    end

    it 'sets the order for one attribute, or every attribute, on every record of a model' do
      ActiveRecordMock.update_precedence_order([cadastre], attribute: :count)
      ActiveRecordMock.update_precedence_order([business_directory, cadastre])
      record.reload.forge

      expect(record).to have_attributes(name: 'From Business Directory', count: 5)
      expect(ActiveRecordMock.precedence_order(attribute: :count).map { |item| item.values_at(:source, :level, :precedence) }.first(3))
        .to eq([[cadastre, :model_attribute, 1], [business_directory, :model, 2], [map_editor, :global, 33]])
    end

    it 'lists the model-wide order as the model level when asked for no attribute' do
      ActiveRecordMock.update_source_precedence(cadastre, 5)

      expect(ActiveRecordMock.precedence_order.first).to eq(source: cadastre, level: :model, precedence: 5, ruleset: nil)
      expect(ActiveRecordMock.precedence_order(attribute: :name).first).to eq(source: cadastre, level: :model, precedence: 5, ruleset: nil)
    end

    it 'lists a source with no global precedence last, with no level' do
      # As for a source whose rules were deleted with it, while its entries, which have no foreign key, stayed
      LaForge::PrecedenceRule.global.where(source_id: cadastre.id).delete_all

      expect(ActiveRecordMock.precedence_order.last).to include(source: cadastre, level: nil, precedence: nil)
    end

    it 'sets the global order, renumbering every source and keeping those it leaves out below, in their order' do
      LaForge.update_precedence_order([cadastre, map_editor])

      ranked = LaForge::DataSource.by_precedence.to_a
      expect(ranked.first(3)).to eq([cadastre, map_editor, business_directory])
      expect(ranked.map(&:precedence)).to eq((1..ranked.size).to_a.reverse)
      expect(record.reload.forge_attributes).to include('name' => 'From Cadastre')
    end

    it 'lists the records that have an order of their own' do
      record.update_precedence_order([cadastre], attribute: :name)
      record.save!

      expect(LaForge::PrecedenceRule.for_records(ActiveRecordMock).pluck(:record_id, :attribute_name)).to eq([[record.id, 'name']])
    end
  end

  # One record's order of sources for every attribute, below its orders for single attributes and above the model's
  describe "a record's precedence for every attribute" do
    before do
      record.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      record.record_data_entries({ name: 'From Business Directory', count: 7 }, business_directory)
      record.record_data_entries({ name: 'From Map Editor', count: 9 }, map_editor)
      record.save!
    end

    def ranked(order) = order.map { |item| item.values_at(:source, :level, :precedence) }

    # Gives `source` a rule of `precedence` for the name at `level`, or leaves it its global precedence at :global
    def rule_at(level, source, precedence)
      case level
      when :record_attribute then record.update_attribute_source_precedence(:name, source, precedence)
      when :record then record.update_source_precedence(source, precedence)
      when :model_attribute then ActiveRecordMock.update_attribute_source_precedence(:name, source, precedence)
      when :model then ActiveRecordMock.update_source_precedence(source, precedence)
      end
    end

    %i[record_attribute record model_attribute model global].combination(2).each do |specific, less_specific|
      it "ranks a source with a rule at the #{specific} level above one whose most specific rule is at the #{less_specific} level, whatever the numbers" do
        rule_at(specific, cadastre, 1)
        rule_at(less_specific, map_editor, 100)
        record.reload.forge!

        expect(record.reload.name).to eq('From Cadastre')
        expect(ranked(record.precedence_order(attribute: :name)).first(2)).to eq([[cadastre, specific, 1], [map_editor, less_specific, less_specific == :global ? 33 : 100]])
      end
    end

    it "sets the record's order for every attribute, saved with the record, ranking the sources it leaves out below" do
      record.update_precedence_order([cadastre, business_directory])
      expect(record.precedence_rules.select(&:new_record?).map(&:attribute_name)).to eq(['', ''])
      record.forge!

      expect(record.reload).to have_attributes(name: 'From Cadastre', count: 5)
      expect(ranked(record.precedence_order).first(3)).to eq([[cadastre, :record, 2], [business_directory, :record, 1], [map_editor, :global, 33]])
      expect(ranked(record.precedence_order(attribute: :count)).first).to eq([cadastre, :record, 2])
    end

    it "ranks a source by the record's rule for the attribute over its own rule for every attribute" do
      record.update_precedence_order([business_directory, cadastre])
      record.update_precedence_order([map_editor], attribute: :name)
      record.update_attribute_source_precedence(:count, business_directory, 1)
      record.forge!

      expect(record.reload).to have_attributes(name: 'From Map Editor', count: 7)
      expect(ranked(record.precedence_order(attribute: :name)).first(3)).to eq([[map_editor, :record_attribute, 1], [business_directory, :record, 2], [cadastre, :record, 1]])
      expect(ranked(record.precedence_order(attribute: :count)).first(2)).to eq([[business_directory, :record_attribute, 1], [cadastre, :record, 1]])
    end

    it "compares precedences only among sources whose most specific rule is the record's rule for every attribute" do
      record.update_source_precedence(cadastre, 3)
      record.update_source_precedence(business_directory, 8)
      ActiveRecordMock.update_source_precedence(map_editor, 1000)
      record.reload.forge!

      expect(record.reload).to have_attributes(name: 'From Business Directory', count: 7)
    end

    it 'saves a precedence set with update_source_precedence at once on a saved record, and with a new record otherwise, and removes it given nil' do
      record.update_source_precedence(cadastre, 4)
      expect(LaForge::PrecedenceRule.for_records(ActiveRecordMock).pluck(:attribute_name, :precedence)).to eq([['', 4]])

      new_record = ActiveRecordMock.new(name: 'New')
      new_record.update_source_precedence(cadastre, 6)
      expect(new_record.source_precedences).to eq('' => { cadastre => 6 })
      new_record.save!
      expect(new_record.reload.source_precedences).to eq('' => { cadastre => 6 })

      record.update_source_precedence(cadastre, nil)
      expect(record.reload.source_precedences).to eq({})
    end

    it "replaces only the record's order for every attribute, leaving orders for single attributes, and removes it given nil" do
      record.update_precedence_order([map_editor], attribute: :name)
      record.update_precedence_order([cadastre, business_directory])
      record.update_precedence_order([business_directory])
      record.forge!

      expect(record.source_precedences).to eq('' => { business_directory => 1 }, 'name' => { map_editor => 1 })
      expect(record.reload).to have_attributes(name: 'From Map Editor', count: 7)

      record.update_precedence_order(nil)
      record.forge!
      expect(record.reload.source_precedences).to eq('name' => { map_editor => 1 })
      expect(record.count).to eq(9)

      record.update_precedence_order([cadastre])
      record.update_precedence_order([], attribute: :name) # leaves the order for every attribute
      record.forge!
      expect(record.reload.source_precedences).to eq('' => { cadastre => 1 })
      expect(record.name).to eq('From Cadastre')
    end

    it "outranks the model's orders, and applies to a source added later only when the order lists it" do
      ActiveRecordMock.update_precedence_order([map_editor], attribute: :name)
      ActiveRecordMock.update_precedence_order([map_editor])
      record.update_precedence_order([business_directory])
      geocoder = LaForge::DataSource.create!(key: 'geocoder', precedence: 1000)
      record.record_data_entries({ name: 'From Geocoder' }, geocoder)
      record.forge!

      expect(record.reload).to have_attributes(name: 'From Business Directory', count: 7)
      expect(ranked(record.precedence_order(attribute: :name)).first(3)).to eq([[business_directory, :record, 1], [map_editor, :model_attribute, 1], [geocoder, :global, 1000]])
      expect(ranked(record.precedence_order).first(2)).to eq([[business_directory, :record, 1], [map_editor, :model, 1]])
    end

    it 'counts unsaved rules, and leaves out rules marked for destruction' do
      record.update_precedence_order([cadastre])
      expect(record.forge_attributes).to include('name' => 'From Cadastre')

      record.save!
      record.update_precedence_order(nil)
      expect(record.precedence_rules.sole).to be_marked_for_destruction
      expect(record.forge_attributes).to include('name' => 'From Map Editor')
      expect(record.source_precedences).to eq({})
    end

    it "reads the record's rules with the record inside a precedence cache, which keeps the model-wide rules it read" do
      rule = ->(record_id) { { record_type: 'ActiveRecordMock', record_id: record_id, attribute_name: '', ruleset: '', recorded_at: Time.current } }
      LaForge.with_precedence_cache do
        record.forge!
        # Written by SQL, as by another process, so nothing clears the cache
        LaForge::PrecedenceRule.insert_all!([rule.(record.id).merge(source_id: cadastre.id, precedence: 1), rule.(0).merge(source_id: business_directory.id, precedence: 1)])

        expect(ranked(record.reload.precedence_order).first(2)).to eq([[cadastre, :record, 1], [map_editor, :global, 33]])
      end

      expect(ranked(record.precedence_order).first(2)).to eq([[cadastre, :record, 1], [business_directory, :model, 1]])
    end

    it "lists the order for every attribute without the record's rules for single attributes" do
      record.update_precedence_order([map_editor], attribute: :name)
      record.update_precedence_order([business_directory, cadastre])

      expect(ranked(record.precedence_order).first(3)).to eq([[business_directory, :record, 2], [cadastre, :record, 1], [map_editor, :global, 33]])
    end

    it 'stores a rule naming one record and no attribute, and still refuses a global rule naming a record or attribute' do
      rule = LaForge::PrecedenceRule.create!(record_type: 'ActiveRecordMock', record_id: record.id, source: cadastre, precedence: 1)

      expect(rule.attribute_name).to eq(LaForge::PrecedenceRule::ANY_ATTRIBUTE)
      expect(record.reload.forge_attributes).to include('name' => 'From Cadastre', 'count' => 5)
      expect { LaForge::PrecedenceRule.create!(record_id: record.id, source: business_directory, precedence: 1) }
        .to raise_error(ActiveRecord::RecordInvalid, /a global rule cannot name a record or attribute/)
    end

    it "moves a record's rules for every attribute when merging duplicates" do
      duplicate = ActiveRecordMock.create!(name: 'Duplicate')
      duplicate.update_source_precedence(cadastre, 2)

      result = LaForge.merge(record, duplicate)

      expect(result).to include(precedence_rules_moved: 1)
      expect(record.reload.source_precedences).to eq('' => { cadastre => 2 })
    end

    it "lists a conflict between both records' rules for every attribute under the blank attribute name when merging duplicates" do
      duplicate = ActiveRecordMock.create!(name: 'Duplicate')
      record.update_source_precedence(cadastre, 1)
      duplicate.update_source_precedence(cadastre, 2)

      result = LaForge.merge(record, duplicate)

      expect(result[:precedence_rules_conflicting]).to eq([{ attribute: LaForge::PrecedenceRule::ANY_ATTRIBUTE, member_key: nil, source: cadastre, kept: :duplicate }])
      expect(record.reload.source_precedences).to eq('' => { cadastre => 2 })
    end

    it "shows the values a record's order for every attribute would change in forge_diff" do
      record.forge!
      record.update_precedence_order([cadastre])

      expect(record.forge_diff).to eq('name' => ['From Map Editor', 'From Cadastre'], 'count' => [9, 5])
      record.forge!
      expect(record.reload).to have_attributes(name: 'From Cadastre', count: 5)
      expect(record.forge_diff).to eq({})
    end

    it 'refuses a nil or blank attribute, which names none, rather than setting the rule for every attribute' do
      precedence = "names no attribute. Pass an attribute's name, or set the precedence for every attribute with update_source_precedence(source, precedence)"
      order = "names no attribute. Pass an attribute's name, or leave out attribute: for the order for every attribute"

      expect { record.update_attribute_source_precedence(nil, cadastre, 5) }.to raise_error(ArgumentError, "ActiveRecordMock#update_attribute_source_precedence was given nil for the attribute, which #{precedence}")
      expect { record.update_attribute_source_precedence('', cadastre, 5, expires_on: map_editor, expires_when: :matches) }
        .to raise_error(ArgumentError, "ActiveRecordMock#update_attribute_source_precedence was given \"\" for the attribute, which #{precedence}")
      expect { ActiveRecordMock.update_attribute_source_precedence(:'', cadastre, 5) }.to raise_error(ArgumentError, "ActiveRecordMock.update_attribute_source_precedence was given :\"\" for the attribute, which #{precedence}")
      expect { record.update_precedence_order([cadastre], attribute: '') }.to raise_error(ArgumentError, "ActiveRecordMock#update_precedence_order was given \"\" for the attribute, which #{order}")
      expect { record.update_precedence_order([cadastre], attribute: ' ') }.to raise_error(ArgumentError, "ActiveRecordMock#update_precedence_order was given \" \" for the attribute, which #{order}")
      expect { ActiveRecordMock.update_precedence_order([cadastre], attribute: '') }.to raise_error(ArgumentError, "ActiveRecordMock.update_precedence_order was given \"\" for the attribute, which #{order}")
      expect { record.precedence_order(attribute: '') }.to raise_error(ArgumentError, "ActiveRecordMock#precedence_order was given \"\" for the attribute, which #{order}")
      expect { ActiveRecordMock.precedence_order(attribute: :'') }.to raise_error(ArgumentError, "ActiveRecordMock.precedence_order was given :\"\" for the attribute, which #{order}")

      expect(record.reload.precedence_rules).to be_empty
      expect(LaForge::PrecedenceRule.for_model(ActiveRecordMock)).to be_empty
    end

    it 'raises Ruby\'s ArgumentError for the attribute passed positionally before the sources' do
      expect { record.update_precedence_order(:name, [cadastre]) }.to raise_error(ArgumentError, /wrong number of arguments \(given 2, expected 1\)/)
      expect { record.precedence_order(:name) }.to raise_error(ArgumentError, /wrong number of arguments \(given 1, expected 0\)/)
    end

    context 'with an attribute group' do
      let(:grouped_model) do
        Class.new(ActiveRecordMock) do
          def self.name = 'ActiveRecordMock'

          laforged attribute_groups: { listing: %i[name count] }
        end
      end
      let(:grouped) { grouped_model.create!(name: 'Original', count: 1) }

      before do
        grouped.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
        grouped.record_data_entries({ name: 'From Map Editor', count: 9 }, map_editor)
        grouped.save!
      end

      it "ranks the group by the record's order for every attribute, below the order set on the group, and raises for an order on one of its attributes" do
        grouped.update_precedence_order([cadastre])
        grouped.forge!
        expect(grouped.reload).to have_attributes(name: 'From Cadastre', count: 5)
        expect(grouped.precedence_order(attribute: :count).first).to include(source: cadastre, level: :record)

        grouped.update_precedence_order([map_editor], attribute: :listing)
        grouped.forge!
        expect(grouped.reload).to have_attributes(name: 'From Map Editor', count: 9)

        expect { grouped.update_precedence_order([cadastre], attribute: :count) }.to raise_error(ArgumentError, /ActiveRecordMock#count is in attribute group listing, which is ranked as a whole; set the precedence on listing/)
      end
    end

    context 'expiring' do
      include ActiveSupport::Testing::TimeHelpers

      it "falls back to the next less specific level once the record's order for every attribute expires at a time" do
        record.update_precedence_order([cadastre], expires_at: 1.week.from_now)
        record.forge!
        expect(record.reload.name).to eq('From Cadastre')

        travel 8.days do
          record.reload.forge!
          expect(record.reload).to have_attributes(name: 'From Map Editor', count: 9)
          expect(record.source_precedences).to eq({})
          expect(record.precedence_order.first).to include(source: map_editor, level: :global)
        end
      end

      it 'expires on a source once it provides a different value for any attribute' do
        record.update_source_precedence(cadastre, 5, expires_on: business_directory)
        record.reload.forge!
        expect(record.reload.name).to eq('From Cadastre')

        record.record_data_entries({ name: 'From Business Directory', count: 7 }, business_directory) # the same values
        record.forge!
        expect(record.reload.precedence_rules.sole.expired?).to be(false)

        record.record_data_entries({ count: 8 }, business_directory)
        record.forge!
        expect(record.reload.precedence_rules.sole.expired?).to be(true)
        expect(record).to have_attributes(name: 'From Map Editor', count: 9)
      end

      it 'expires on a source with expires_when: :records once it provides any value' do
        record.update_precedence_order([cadastre], expires_on: business_directory, expires_when: :records)
        record.save!
        record.record_data_entries({ count: 7 }, business_directory) # the same value
        record.forge!

        expect(record.reload.precedence_rules.sole.expired?).to be(true)
        expect(record.name).to eq('From Map Editor')
      end

      it 'raises for expires_when: :matches, which compares values one attribute at a time, saying what to pass instead, and sets nothing' do
        compares = "expires_when: :matches compares a rule's source's value for one attribute with that of expires_on:, and a rule for every attribute has no one value to compare."
        expect { record.update_precedence_order([map_editor], expires_on: cadastre, expires_when: :matches) }
          .to raise_error(ArgumentError, "ActiveRecordMock#update_precedence_order: #{compares} Pass attribute: for each attribute whose order should end on a match, or expire this one with expires_when: :changes or :records")
        expect { record.update_source_precedence(map_editor, 5, expires_on: cadastre, expires_when: :matches) }
          .to raise_error(ArgumentError, "ActiveRecordMock#update_source_precedence: #{compares} Use update_attribute_source_precedence(attribute, ...) for each attribute whose precedence " \
                                         'should end on a match, or expire this one with expires_when: :changes or :records')
        expect(record.precedence_rules).to be_empty
      end

      it 'raises for an expiry with nothing to expire' do
        expect { record.update_precedence_order([], expires_at: 1.week.from_now) }.to raise_error(ArgumentError, /ActiveRecordMock#update_precedence_order with no sources removes it, so there is nothing to expire/)
        expect { record.update_source_precedence(cadastre, nil, expires_on: map_editor) }.to raise_error(ArgumentError, /ActiveRecordMock#update_source_precedence with a nil precedence removes it/)
      end
    end
  end

  # A model that has some records rank an attribute by the model-wide and global rules for a while, as the
  # application's state says, while the records keep the orders of their own
  describe 'skipping the record levels' do
    include ActiveSupport::Testing::TimeHelpers

    around do |example|
      example.run
    ensure
      LaForge.skip_record_levels = nil
    end

    # The names, as rules are stored under them, of the attributes whose record levels are skipped
    let(:skipped) { Set.new }
    let(:model) do
      names = skipped
      Class.new(ActiveRecordMock) do
        def self.name = 'ActiveRecordMock'

        laforged skip_record_levels: ->(_record, attribute_name) { names.include?(attribute_name) }
      end
    end
    let(:record) { model.create!(name: 'Original', count: 1) }

    before do
      record.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      record.record_data_entries({ name: 'From Business Directory', count: 7 }, business_directory)
      record.record_data_entries({ name: 'From Map Editor', count: 9 }, map_editor)
      record.save!
    end

    def ranked(order) = order.map { |item| item.values_at(:source, :level, :precedence) }

    # Returns a model of the mocks' table, laforged in `body`, whose records have the entries the group's record has
    def model_with_entries(&body)
      klass = Class.new(ActiveRecordMock) do
        def self.name = 'ActiveRecordMock'
      end
      klass.class_eval(&body)
      klass.find(record.id)
    end

    it "ranks the attribute by the model-wide and global rules, with none of the record's rules deleted" do
      record.update_precedence_order([cadastre], attribute: :name)
      record.update_precedence_order([business_directory])
      record.forge!
      expect(record.reload).to have_attributes(name: 'From Cadastre', count: 7)

      skipped << 'name'
      record.forge!

      expect(record.reload).to have_attributes(name: 'From Map Editor', count: 7) # the order for every attribute still ranks count
      expect(record.source_precedences).to eq('name' => { cadastre => 1 }, '' => { business_directory => 1 })
      expect(LaForge::PrecedenceRule.for_records(ActiveRecordMock).pluck(:attribute_name)).to contain_exactly('name', '')
    end

    it "ranks by the record's own rules again once the setting no longer skips them" do
      record.update_precedence_order([cadastre], attribute: :name)
      skipped << 'name'
      record.forge!
      expect(record.reload.name).to eq('From Map Editor')

      skipped.delete('name')
      record.forge!

      expect(record.reload.name).to eq('From Cadastre')
    end

    it 'skips nothing where the setting gives nil or false' do
      answer = nil
      plain = model_with_entries { laforged skip_record_levels: ->(_record, _attribute_name) { answer } }
      plain.update_precedence_order([cadastre], attribute: :name)
      plain.save!

      [nil, false].each do |value|
        answer = value
        expect(plain.tap(&:forge!).reload.name).to eq('From Cadastre')
      end
      answer = 'yes'
      expect(plain.tap(&:forge!).reload.name).to eq('From Map Editor')
    end

    it "ranks by the model's order for the attribute below the record's" do
      ActiveRecordMock.update_precedence_order([business_directory], attribute: :name)
      record.update_precedence_order([cadastre], attribute: :name)
      skipped << 'name'
      record.forge!

      expect(record.reload.name).to eq('From Business Directory')
      expect(ranked(record.precedence_order(attribute: :name)).first(2)).to eq([[business_directory, :model_attribute, 1], [map_editor, :global, 33]])
    end

    it "ranks by the model's order for the attribute in the record's ruleset" do
      in_north = model_with_entries { laforged ruleset_selector: ->(_record) { 'north' }, skip_record_levels: ->(_record, attribute_name) { attribute_name == 'name' } }
      ActiveRecordMock.update_precedence_order([business_directory], attribute: :name, ruleset: 'north')
      in_north.update_precedence_order([cadastre], attribute: :name)
      in_north.save!
      in_north.forge!

      expect(in_north.reload.name).to eq('From Business Directory')
      expect(in_north.precedence_order(attribute: :name).first).to eq(source: business_directory, level: :model_attribute, precedence: 1, ruleset: 'north')
    end

    it 'skips a precedence passed when recording, which is a rule for the attribute' do
      record.record_data_entries({ name: 'From Cadastre' }, cadastre, precedence: 100)
      record.forge!
      expect(record.reload.name).to eq('From Cadastre')

      skipped << 'name'
      record.forge!

      expect(record.reload.name).to eq('From Map Editor')
      expect(record.source_precedences).to eq('name' => { cadastre => 100 })
    end

    it 'reports the precedence order and resolved entries the forge uses' do
      record.update_precedence_order([cadastre])
      record.save!
      skipped << 'name'
      cadastre_name = record.data_entries.find { |entry| entry.attribute_name == 'name' && entry.source_id == cadastre.id }

      expect(record.forge_diff).to eq('name' => ['Original', 'From Map Editor'], 'count' => [1, 5])
      expect(record.forge_diff(through_setters: true)).to eq('name' => ['Original', 'From Map Editor'], 'count' => [1, 5])
      expect(record.resolved_source(:name)).to eq(map_editor)
      expect(record.resolved_entry(:name).value).to eq('From Map Editor')
      expect(record.resolved_entries.transform_values(&:value)).to eq('name' => 'From Map Editor', 'count' => 5)
      expect(cadastre_name.effective_precedence).to eq(31)
      expect(LaForge::DataEntry.in_precedence_order(record.data_entries.select { |entry| entry.attribute_name == 'name' }).map(&:source)).to eq([map_editor, business_directory, cadastre])
      expect(ranked(record.precedence_order(attribute: :name)).first).to eq([map_editor, :global, 33])
      expect(ranked(record.precedence_order(attribute: :count)).first).to eq([cadastre, :record, 1])
      expect(ranked(record.precedence_order).first).to eq([cadastre, :record, 1]) # the order for every attribute, which names no one attribute
    end

    it 'lists an inactive source where it would rank with the record levels skipped' do
      record.update_precedence_order([map_editor, cadastre], attribute: :name)
      record.save!
      skipped << 'name'
      map_editor.update!(active: false)

      expect(ranked(record.precedence_order(attribute: :name, include_inactive: true)).first(2)).to eq([[map_editor, :global, 33], [business_directory, :global, 32]])
      expect(record.precedence_order(attribute: :name).map { |item| item[:source] }).not_to include(map_editor)
    end

    it 'skips the record levels of an unsaved record' do
      fresh = model.new(name: 'Original')
      fresh.record_data_entries({ name: 'From Cadastre' }, cadastre, precedence: 100)
      fresh.record_data_entries({ name: 'From Map Editor' }, map_editor)
      skipped << 'name'

      expect(fresh.forge_attributes).to eq('name' => 'From Map Editor')
    end

    it "sets and removes the record's own rules as usual while they are skipped" do
      skipped << 'name'
      record.update_attribute_source_precedence(:name, cadastre, 5)
      record.update_precedence_order([business_directory], attribute: :count)
      record.save!
      expect(record.reload.source_precedences).to eq('name' => { cadastre => 5 }, 'count' => { business_directory => 1 })
      expect(record.tap(&:forge!).reload).to have_attributes(name: 'From Map Editor', count: 7)

      record.update_attribute_source_precedence(:name, cadastre, nil)
      expect(record.reload.source_precedences).to eq('count' => { business_directory => 1 })
    end

    it "skips no rule for every attribute where the attribute's name is asked about, so precedence_order without attribute: still lists the record's order" do
      always = model_with_entries { laforged skip_record_levels: ->(_record, _attribute_name) { true } }
      always.update_precedence_order([cadastre])
      always.save!

      expect(always.tap(&:forge!).reload).to have_attributes(name: 'From Map Editor', count: 9)
      expect(always.precedence_order.first.values_at(:source, :level)).to eq([cadastre, :record])
      expect(always.precedence_order(attribute: :name).first.values_at(:source, :level)).to eq([map_editor, :global])
    end

    it 'ends an order on a match while its record levels are skipped' do
      record.update_precedence_order([cadastre], attribute: :name, expires_on: map_editor, expires_when: :matches)
      record.save!
      skipped << 'name'
      expect(record.tap(&:forge!).reload.name).to eq('From Map Editor') # skipped, not ended

      record.record_data_entries({ name: 'From Cadastre' }, map_editor)
      record.forge!
      expect(record.reload.precedence_rules.sole.expired?).to be(true)
      skipped.delete('name')
      record.record_data_entries({ name: 'Renamed In Map Editor' }, map_editor)
      record.forge!

      expect(record.reload.name).to eq('Renamed In Map Editor')
    end

    it 'never asks about a record with no rules of its own' do
      asked = []
      quiet = model_with_entries { laforged skip_record_levels: ->(_record, attribute_name) { asked << attribute_name } }
      ActiveRecordMock.update_precedence_order([cadastre], attribute: :name)
      quiet.forge!

      expect(quiet.reload.name).to eq('From Cadastre')
      expect(asked).to be_empty
    end

    it 'asks at most twice per entry a forge ranks, for a record with several rules' do
      asked = []
      counted = model_with_entries { laforged skip_record_levels: ->(_record, attribute_name) { asked << attribute_name; false } }
      counted.update_precedence_order([cadastre], attribute: :name)
      counted.update_precedence_order([business_directory])
      counted.save!
      counted.forge!

      expect(asked.size).to be <= 2 * counted.data_entries.size
      expect(asked.uniq).to contain_exactly('name', 'count')
    end

    it 'changes nothing on a model without a setting' do
      plain = ActiveRecordMock.find(record.id)
      plain.update_precedence_order([cadastre], attribute: :name)
      plain.forge!

      expect(plain.reload.name).to eq('From Cadastre')
      expect(ActiveRecordMock.laforge.skip_record_levels).to be_nil
    end

    it "asks each time it ranks, so one record's answer never reaches another" do
      other = model.create!(name: 'Original')
      other.record_data_entries({ name: 'From Cadastre' }, cadastre)
      other.record_data_entries({ name: 'From Map Editor' }, map_editor)
      [record, other].each { |each_record| each_record.update_precedence_order([cadastre], attribute: :name) }
      [record, other].each(&:save!)
      skipping = other
      LaForge.skip_record_levels = ->(skipped_record, _attribute_name) { skipped_record.equal?(skipping) }
      shared = [record, other].map { |each_record| ActiveRecordMock.find(each_record.id) } # ActiveRecordMock has no setting of its own, so the module's applies
      skipping = shared.last

      LaForge.with_precedence_cache do
        shared.each(&:forge!)
        expect(shared.map { |each_record| each_record.reload.name }).to eq(['From Cadastre', 'From Map Editor'])

        skipping = shared.first
        shared.reverse_each(&:forge!)
        expect(shared.map { |each_record| each_record.reload.name }).to eq(['From Map Editor', 'From Cadastre'])
      end
    end

    it "asks about an attribute in a group by the group's name, as a String" do
      asked = []
      grouped = model_with_entries do
        laforged attribute_groups: { listing: %i[name count] }, skip_record_levels: ->(_record, attribute_name) { asked << attribute_name }
      end
      grouped.update_precedence_order([cadastre], attribute: :listing)
      grouped.save!
      grouped.forge!

      expect(grouped.reload).to have_attributes(name: 'From Map Editor', count: 9)
      expect(asked.uniq).to eq(['listing'])
    end

    describe 'declaring the setting' do
      # A concern that defines the method a Symbol setting names
      let(:concern) do
        Module.new do
          extend ActiveSupport::Concern

          def follows_model_order?(attribute_name) = attribute_name == 'name'
        end
      end

      def name_forged_by(klass)
        found = klass.find(record.id)
        found.update_precedence_order([cadastre], attribute: :name)
        found.save!
        found.tap(&:forge!).reload.name
      end

      it 'calls a method the Symbol names, whether a concern included before or after `laforged`, or a parent class, defines it' do
        mixin = concern
        before = model_with_entries { include mixin; laforged skip_record_levels: :follows_model_order? }.class
        after = model_with_entries { laforged skip_record_levels: :follows_model_order?; include mixin }.class
        parent = Class.new(ActiveRecordMock) { def self.name = 'ActiveRecordMock'; include mixin }
        child = Class.new(parent) { def self.name = 'ActiveRecordMock'; laforged skip_record_levels: :follows_model_order? }

        expect([before, after, child].map { |klass| name_forged_by(klass) }).to eq(['From Map Editor'] * 3)
      end

      it 'raises for a Symbol naming a private method, as for one the model does not define, saying what to define' do
        hidden = model_with_entries do
          laforged skip_record_levels: :follows_model_order?

          private

          def follows_model_order?(_attribute_name) = true
        end
        hidden.update_precedence_order([cadastre], attribute: :name)

        expect { hidden.forge! }.to raise_error(ArgumentError, /ActiveRecordMock's laforged skip_record_levels: names :follows_model_order\?, which is not a public method ActiveRecordMock defines. Define ActiveRecordMock#follows_model_order\? as a public method/)
      end

      it "reaches a subclass, as with single table inheritance, from its parent's declaration" do
        subclass = Class.new(model) { def self.name = 'ActiveRecordMock' }

        skipped << 'name'
        expect(name_forged_by(subclass)).to eq('From Map Editor')
      end

      it "applies LaForge.skip_record_levels to every model without a setting of its own, and the model's own in its place, false skipping none" do
        LaForge.skip_record_levels = ->(_record, attribute_name) { attribute_name == 'name' }
        never = model_with_entries { laforged skip_record_levels: false }.class
        own = model_with_entries { laforged skip_record_levels: ->(_record, _attribute_name) { false } }.class

        expect(name_forged_by(ActiveRecordMock)).to eq('From Map Editor')
        expect(name_forged_by(never)).to eq('From Cadastre')
        expect(name_forged_by(own)).to eq('From Cadastre')
      end

      it 'calls a method LaForge.skip_record_levels names on every model without a setting of its own' do
        LaForge.skip_record_levels = :follows_model_order?
        mixin = concern
        following = model_with_entries { include mixin }.class

        expect(name_forged_by(following)).to eq('From Map Editor')
      end

      it "raises at a model's first ranking, naming where it was declared, for a Symbol naming no public method taking the attribute's name" do
        LaForge.skip_record_levels = :follows_model_order?
        plain = ActiveRecordMock.find(record.id) # no rules of its own, so nothing would ask the setting
        expect { plain.forge! }
          .to raise_error(ArgumentError, /LaForge.skip_record_levels names :follows_model_order\?, which is not a public method ActiveRecordMock defines. Define ActiveRecordMock#follows_model_order\? as a public method taking the attribute's name/)
        expect { ActiveRecordMock.precedence_order(attribute: :name) }.to raise_error(ArgumentError, /is not a public method ActiveRecordMock defines/)

        no_argument = model_with_entries do
          laforged skip_record_levels: :follows_model_order?

          def follows_model_order? = true
        end
        expect { no_argument.forge! }
          .to raise_error(ArgumentError, /ActiveRecordMock's laforged skip_record_levels: names :follows_model_order\?, but ActiveRecordMock#follows_model_order\? does not take one argument, and it is called with the attribute's name. Define it as `def follows_model_order\?\(attribute_name\)`/)
        expect { no_argument.class.precedence_order(attribute: :name) }.to raise_error(ArgumentError, /does not take one argument/)
      end

      it 'raises for a Symbol the model answers only through method_missing, as it defines no such public method' do
        missing = model_with_entries do
          laforged skip_record_levels: :follows_model_order?

          def respond_to_missing?(name, include_private = false) = name == :follows_model_order? || super

          def method_missing(name, *arguments) = name == :follows_model_order? || super
        end
        expect(missing).to respond_to(:follows_model_order?)

        expect { missing.forge! }.to raise_error(ArgumentError, /names :follows_model_order\?, which is not a public method ActiveRecordMock defines. Define ActiveRecordMock#follows_model_order\? as a public method/)
      end

      it "raises when declared for a lambda that cannot take the record and the attribute's name, and accepts a proc, which takes any" do
        expect { Class.new(ActiveRecordMock) { def self.name = 'OtherMock' }.laforged(skip_record_levels: ->(place) { place.persisted? }) }
          .to raise_error(ArgumentError, /OtherMock laforged skip_record_levels: is called with the record and the attribute's name, but #<Proc.*\(lambda\)> does not take two arguments. Give it both, as ->\(record, attribute_name\) \{ ... \}/)
        expect { LaForge.skip_record_levels = ->(_record, _attribute_name, _source) { true } }.to raise_error(ArgumentError, /LaForge.skip_record_levels = is called with the record and the attribute's name/)
        expect(LaForge.skip_record_levels).to be_nil
        one_argument = Module.new { def self.follows_model_order?(_record) = true }.method(:follows_model_order?)
        expect { LaForge.skip_record_levels = one_argument }.to raise_error(ArgumentError, /LaForge.skip_record_levels = is called with the record and the attribute's name, but #<Method.*> does not take two arguments/)

        loose = model_with_entries { laforged skip_record_levels: proc { |_record| true } }
        loose.update_precedence_order([cadastre], attribute: :name)
        expect(loose.tap(&:forge!).reload.name).to eq('From Map Editor')
      end

      it 'accepts the same setting declared again, and raises for a subclass declaring another over its parent\'s, false included' do
        setting = ->(_record, attribute_name) { attribute_name == 'name' }
        twice = Class.new(ActiveRecordMock) { def self.name = 'ActiveRecordMock' }
        expect { 2.times { twice.laforged(skip_record_levels: setting) } }.not_to raise_error
        expect { 2.times { twice.laforged(skip_record_levels: :follows_model_order?) } }.to raise_error(ArgumentError, /in one call only/)

        [false, ->(_record, _attribute_name) { false }].each do |other|
          subclass = Class.new(twice) { def self.name = 'ActiveRecordMock' }
          expect { subclass.laforged(skip_record_levels: other) }
            .to raise_error(ArgumentError, /ActiveRecordMock `laforged skip_record_levels:` is #{Regexp.escape(other.inspect)}, but an earlier `laforged` call, on ActiveRecordMock or a model it inherits from, declared/)
        end
      end

      it 'raises for anything but a Symbol, a Proc or, on a model, false, and for a model declaring another setting than before' do
        expect { LaForge.skip_record_levels = 'name' }
          .to raise_error(ArgumentError, /LaForge.skip_record_levels = takes a method name \(Symbol\) or a Proc given the record and the attribute's name, or nil, not String "name"/)
        expect { LaForge.skip_record_levels = false }.to raise_error(ArgumentError, /not FalseClass false/)
        expect { Class.new(ActiveRecordMock) { def self.name = 'OtherMock' }.laforged(skip_record_levels: true) }
          .to raise_error(ArgumentError, /OtherMock laforged skip_record_levels: takes a method name \(Symbol\) or a Proc given the record and the attribute's name, false to skip none, or nil, not TrueClass true/)
        expect { model.laforged(skip_record_levels: :follows_model_order?) }
          .to raise_error(ArgumentError, /ActiveRecordMock `laforged skip_record_levels:` is :follows_model_order\?, but an earlier `laforged` call, on ActiveRecordMock or a model it inherits from, declared #<Proc.*Declare ActiveRecordMock's skip_record_levels setting in one call only/)
      end
    end

    it "still ends the record's order on a source while its record levels are skipped" do
      record.update_precedence_order([cadastre], attribute: :name, expires_on: business_directory)
      record.save!
      skipped << 'name'
      expect(record.tap(&:forge!).reload.name).to eq('From Map Editor') # skipped, not ended

      record.record_data_entries({ name: 'Renamed In Business Directory' }, business_directory)
      record.forge!
      expect(record.reload.precedence_rules.sole.expired?).to be(true)
      skipped.delete('name')
      record.forge!

      expect(record.reload.name).to eq('From Map Editor')
    end

    it "still ends the record's order at its time while its record levels are skipped" do
      record.update_precedence_order([cadastre], attribute: :name, expires_at: 1.week.from_now)
      record.save!
      skipped << 'name'
      expect(record.tap(&:forge!).reload.name).to eq('From Map Editor') # skipped, not ended

      travel 8.days do
        skipped.delete('name')
        record.reload.forge!

        expect(record.reload.name).to eq('From Map Editor')
        expect(record.precedence_rules.sole.expired?).to be(true)
      end
    end
  end

  # An editor's change that should hold for a while, or until a source provides a different value, after which the
  # record goes back to what its sources say without it
  describe 'expiring a change' do
    include ActiveSupport::Testing::TimeHelpers

    before do
      record.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      record.record_data_entries({ name: 'From Business Directory', count: 7 }, business_directory)
      record.forge!
    end

    it 'falls back to the next source once a value expires, from the next forge, and keeps the expired entry' do
      record.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor, expires_at: 1.week.from_now)
      record.forge!
      expect(record.reload.name).to eq('Renamed in the Map Editor')

      travel 8.days do
        expect(record.reload.name).to eq('Renamed in the Map Editor') # nothing changes until the next forge
        record.forge!
        expect(record.reload.name).to eq('From Business Directory')
        expect(record.data_entries.with_source(map_editor).sole).to have_attributes(value: 'Renamed in the Map Editor', expired?: true)
      end
    end

    it 'expires a value once the source it expires on provides a different value for the attribute' do
      record.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor, expires_on: cadastre)
      record.forge!
      record.reload.record_data_entries({ count: 6 }, cadastre) # another attribute
      record.forge!
      record.reload.record_data_entries({ name: 'From Cadastre' }, cadastre) # the same value, as an import that runs again
      record.forge!
      expect(record.reload.name).to eq('Renamed in the Map Editor')

      record.record_data_entries({ name: 'Corrected by Cadastre' }, cadastre)
      record.forge!

      expect(record.reload.name).to eq('From Business Directory')
      expect(record.data_entries.with_source(map_editor).sole).to have_attributes(expires_at: be_within(1.minute).of(Time.current), expires_on_source: cadastre)
    end

    it "compares the source's value with its own entry, not with the forged value" do
      record.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor, expires_on: cadastre)
      record.forge!

      record.reload.record_data_entries({ name: 'Renamed in the Map Editor' }, cadastre) # the forged value, but not cadastre's
      record.forge!

      expect(record.reload.name).to eq('From Business Directory')
    end

    it 'expires a value once the source it expires on provides the attribute for the first time' do
      record.record_data_entries({ active: false }, map_editor, expires_on: cadastre)
      record.forge!

      record.reload.record_data_entries({ active: false }, cadastre) # cadastre had no entry for it
      record.forge!

      expect(record.data_entries.with_source(map_editor).sole.expired?).to be(true)
    end

    it 'compares values as they are stored, so a symbol and its string are the same value' do
      record.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor, expires_on: cadastre)
      record.forge!

      record.reload.record_data_entries({ name: :'From Cadastre' }, cadastre)
      record.forge!

      expect(record.reload.name).to eq('Renamed in the Map Editor')
    end

    it 'counts a change not saved yet as made now, so only a later recording ends it' do
      travel_to(Time.current.change(usec: 0)) do # one instant for the whole save
        record.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor, expires_on: cadastre)
        record.record_data_entries({ name: 'From Cadastre' }, cadastre)
        record.forge!
      end
      expect(record.reload.name).to eq('Renamed in the Map Editor')

      record.record_data_entries({ name: 'Corrected by Cadastre' }, cadastre)
      record.forge!
      expect(record.reload.name).to eq('From Business Directory')
    end

    it "expires a record's precedence order, so the order at the next less specific level applies again" do
      record.update_precedence_order([cadastre], attribute: :name, expires_at: 1.week.from_now)
      record.update_precedence_order([cadastre], attribute: :count, expires_on: business_directory)
      record.forge!
      expect(record.reload).to have_attributes(name: 'From Cadastre', count: 5)

      record.record_data_entries({ count: 8 }, business_directory)
      record.forge!
      expect(record.reload).to have_attributes(name: 'From Cadastre', count: 8)

      travel 8.days do
        record.reload.forge!
        expect(record.reload.name).to eq('From Business Directory')
        expect(record.precedence_order(attribute: :name).first).to eq(source: map_editor, level: :global, precedence: 33, ruleset: nil)
        expect(record.source_precedences).to eq({})
        expect(record.precedence_rules.size).to eq(2) # both expired rules are kept
      end
    end

    it 'expires a value and the precedence that keeps it on top together, set in one save' do
      record.record_data_entries({ name: 'Pinned by Cadastre' }, cadastre, precedence: 100, expires_on: business_directory)
      record.save!
      record.forge!
      expect(record.reload.name).to eq('Pinned by Cadastre')

      record.record_data_entries({ name: 'Renamed by Business Directory' }, business_directory)
      record.forge!

      expect(record.reload.name).to eq('Renamed by Business Directory')
      expect(LaForge::PrecedenceRule.for_records(ActiveRecordMock).expired.pluck(:source_id)).to eq([cadastre.id])
    end

    it 'replaces the expiry when the value is recorded or the order set again, and clears it when left out' do
      record.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor, expires_at: 1.week.from_now)
      record.update_precedence_order([map_editor], attribute: :name, expires_on: cadastre)
      record.save!
      record.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor, expires_at: 2.weeks.from_now)
      record.update_precedence_order([map_editor], attribute: :name)
      record.save!

      expect(record.data_entries.with_source(map_editor).sole.expires_at).to be_within(1.minute).of(2.weeks.from_now)
      expect(record.precedence_rules.sole).to have_attributes(expires_at: nil, expires_on_source_id: nil)

      record.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor)
      record.save!
      expect(record.data_entries.with_source(map_editor).sole.expires_at).to be_nil
    end

    it 'lists what expires before a time, so the application can forge those records on time and warn ahead of it' do
      record.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor, expires_at: 3.days.from_now)
      record.update_precedence_order([cadastre], attribute: :count, expires_at: 10.days.from_now)
      record.save!

      expect(LaForge::DataEntry.expiring(before: 1.week.from_now).pluck(:record_id, :attribute_name)).to eq([[record.id, 'name']])
      expect(LaForge::PrecedenceRule.expiring(before: 1.week.from_now)).to be_empty
      expect(LaForge::PrecedenceRule.expiring(before: 2.weeks.from_now).pluck(:record_id)).to eq([record.id])
      travel 4.days do
        expect(LaForge::DataEntry.expired.count).to eq(1)
        expect(LaForge::DataEntry.unexpired.count).to eq(4)
      end
    end

    it 'publishes the expiry with the change it records, and an expiry changed alone, but nothing when it passes' do
      events = []
      subscription = ActiveSupport::Notifications.subscribe(LaForge::DataEntry::CHANGED) { |*, payload| events << payload.slice(:source_id, :value, :expires_at, :expires_on_source_id) }
      expires_at = 1.week.from_now
      record.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor, expires_at: expires_at)
      record.forge!
      record.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor) # the same value, its expiry cleared
      record.forge!
      record.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor, expires_at: 1.day.from_now)
      record.forge!

      travel 2.days do
        expect { record.reload.forge! }.not_to change(events, :size) # an expiry passing changes no entry
        expect(record.reload.name).to eq('From Business Directory')
      end

      renamed = { source_id: map_editor.id, value: 'Renamed in the Map Editor', expires_on_source_id: nil }
      expect(events).to match([renamed.merge(expires_at: be_within(1.second).of(expires_at)), renamed.merge(expires_at: nil),
                               renamed.merge(expires_at: be_within(1.minute).of(1.day.from_now))])
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it 'publishes the waiting entry when an expiry on a source fires and the entry is saved' do
      record.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor, expires_on: cadastre)
      record.forge!
      events = []
      subscription = ActiveSupport::Notifications.subscribe(LaForge::DataEntry::CHANGED) { |*, payload| events << payload.slice(:source_id, :value_was, :value, :expires_at, :expires_on_source_id) }

      record.record_data_entries({ name: 'Corrected by Cadastre' }, cadastre)
      record.forge!

      expect(events).to contain_exactly({ source_id: cadastre.id, value_was: 'From Cadastre', value: 'Corrected by Cadastre', expires_at: nil, expires_on_source_id: nil },
                                        { source_id: map_editor.id, value_was: 'Renamed in the Map Editor', value: 'Renamed in the Map Editor',
                                          expires_at: be_within(1.minute).of(Time.current), expires_on_source_id: cadastre.id })
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it 'expires a belongs_to association recorded as its foreign key' do
      parent = ActiveRecordMock.create!(name: 'Parent')
      record.record_data_entries({ parent: parent }, map_editor, expires_at: 1.week.from_now)
      record.forge!

      expect(record.reload.parent).to eq(parent)
      expect(record.data_entries.with_attribute(:parent_id).sole.expires_at).to be_within(1.second).of(1.week.from_now)
    end

    it 'applies an expiry on part of an attribute group to the whole group' do
      grouped_model = Class.new(ActiveRecordMock) do
        def self.name = 'ActiveRecordMock'

        laforged attribute_groups: { listing: %i[name count] }
      end
      grouped = grouped_model.find(record.id)
      grouped.record_data_entries({ name: 'From Map Editor', count: 9 }, map_editor)
      grouped.forge!
      grouped.data_entries.with_source(map_editor).with_attribute(:count).sole.update!(expires_at: 1.day.ago) # set on one attribute outside LaForge

      expect(grouped.reload.forge_attributes).to eq('name' => 'From Business Directory', 'count' => 7)
    end

    it 'expires an attribute group once the source it expires on provides a different value for any of its attributes' do
      grouped_model = Class.new(ActiveRecordMock) do
        def self.name = 'ActiveRecordMock'

        laforged attribute_groups: { listing: %i[name count] }
      end
      grouped = grouped_model.find(record.id)
      grouped.record_data_entries({ name: 'From Map Editor', count: 9 }, map_editor, expires_on: cadastre)
      grouped.forge!
      grouped.reload.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre) # the same values
      grouped.forge!
      expect(grouped.reload).to have_attributes(name: 'From Map Editor', count: 9)

      grouped.record_data_entries({ name: 'From Cadastre', count: 6 }, cadastre)
      grouped.forge!

      expect(grouped.reload).to have_attributes(name: 'From Business Directory', count: 7)
    end

    it 'raises for an expiry it cannot apply, saying what to pass' do
      expect { record.record_data_entries({ name: 'Renamed' }, map_editor, expires_at: '2030-01-01') }.to raise_error(ArgumentError, /expires_at: must be a time, such as 2.weeks.from_now, not "2030-01-01"/)
      expect { record.record_data_entries({ name: 'Renamed' }, map_editor, expires_on: map_editor) }.to raise_error(ArgumentError, /expires_on: names the source these values come from.*Pass another source, whose different values should end the change/)
      expect { record.update_precedence_order([], attribute: :name, expires_at: 1.week.from_now) }.to raise_error(ArgumentError, /update_precedence_order\(attribute: :name\) with no sources removes it, so there is nothing to expire/)
      expect { record.update_attribute_source_precedence(:name, cadastre, nil, expires_on: map_editor) }.to raise_error(ArgumentError, /with a nil precedence removes it/)
      expect { LaForge::PrecedenceRule.create!(record_type: 'ActiveRecordMock', attribute_name: 'name', source: cadastre, precedence: 1, expires_at: 1.week.from_now) }
        .to raise_error(ArgumentError, /Only a precedence rule on one record can expire, and this is a model-wide rule on ActiveRecordMock/)
      expect { LaForge::PrecedenceRule.global.find_by!(source: cadastre).update!(expires_on_source: map_editor) }.to raise_error(ArgumentError, /this is a global rule/)
    end
  end

  # When the application decides a source no longer provides a record, but its entries should stay readable and come
  # back into use when values from the source are recorded again
  describe "expiring a source's entries on a record" do
    include ActiveSupport::Testing::TimeHelpers

    before do
      record.record_data_entries({ name: 'From Cadastre', count: 5 }, cadastre)
      record.record_data_entries({ name: 'From Business Directory', count: 7, active: false }, business_directory)
      record.forge!
    end

    def entries_of(source) = record.data_entries.reload.with_source(source).index_by(&:attribute_name)

    it 'expires every entry the source has on the record, keeps them, and falls back to the next source at the forge' do
      record.forge! { record.expire_data_entries(business_directory) }

      expect(record.reload).to have_attributes(name: 'From Cadastre', count: 5, active: false) # no other source has active, so it keeps its value
      expect(entries_of(business_directory).values).to all(have_attributes(expired?: true, expires_on_source_id: nil, expires_when: 'changes'))
      expect(entries_of(business_directory).transform_values(&:value)).to eq('name' => 'From Business Directory', 'count' => 7, 'active' => false)
      expect(entries_of(cadastre).values).to all(have_attributes(expires_at: nil))
    end

    it 'expires only the attributes passed' do
      record.forge! { record.expire_data_entries(business_directory, attributes: %i[name]) }

      expect(record.reload).to have_attributes(name: 'From Cadastre', count: 7)
      expect(entries_of(business_directory).transform_values(&:expired?)).to eq('name' => true, 'count' => false, 'active' => false)
    end

    it 'stamps the time of the call' do
      record.expire_data_entries(business_directory)
      record.save!

      expect(entries_of(business_directory).values.map(&:expires_at)).to all(be_within(1.minute).of(Time.current)).and(satisfy { |times| times.uniq.size == 1 })
    end

    it 'writes nothing until the record is saved' do
      record.expire_data_entries(business_directory)

      expect(record.data_entries.with_source(business_directory).where.not(expires_at: nil)).not_to exist
      record.save!
      expect(record.data_entries.with_source(business_directory).where.not(expires_at: nil).count).to eq(3)
    end

    it 'keeps the expiry of an entry already expired, and moves a later one forward' do
      earlier = 1.day.ago.change(usec: 0)
      travel_to(2.days.ago) { record.record_data_entries({ name: 'Renamed' }, map_editor, expires_at: earlier) }
      record.record_data_entries({ count: 1 }, map_editor, expires_at: 1.month.from_now)
      record.save!

      record.expire_data_entries(map_editor)
      record.save!

      expect(entries_of(map_editor)['name'].expires_at).to eq(earlier)
      expect(entries_of(map_editor)['count'].expires_at).to be_within(1.minute).of(Time.current)
    end

    it 'publishes the expiry once, and nothing when called again' do
      events = []
      subscription = ActiveSupport::Notifications.subscribe(LaForge::DataEntry::CHANGED) { |*, payload| events << payload }
      record.expire_data_entries(business_directory, attributes: :name)
      record.save!
      travel 1.minute do
        record.expire_data_entries(business_directory, attributes: :name)
        record.save!
      end

      expect(events.sole).to include(attribute_name: 'name', source_id: business_directory.id, value_was: 'From Business Directory', value: 'From Business Directory', expires_at: be_present)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it 'clears the expiry when the attribute is recorded from the source again' do
      record.forge! { record.expire_data_entries(business_directory) }
      record.forge! { record.record_data_entries({ name: 'From Business Directory' }, business_directory) }

      expect(record.reload).to have_attributes(name: 'From Business Directory', count: 5)
      expect(entries_of(business_directory).transform_values(&:expired?)).to eq('name' => false, 'count' => true, 'active' => true)
    end

    it "does not fire a change's expiry on the source when the source comes back with the same value, and fires one on any value" do
      record.record_data_entries({ name: 'Renamed until the directory changes' }, map_editor, expires_on: business_directory)
      record.record_data_entries({ count: 99 }, map_editor, expires_on: business_directory, expires_when: :records)
      record.forge!
      record.forge! { record.expire_data_entries(business_directory) }

      record.forge! { record.record_data_entries({ name: 'From Business Directory', count: 7 }, business_directory) }

      expect(record.reload).to have_attributes(name: 'Renamed until the directory changes', count: 7)
      expect(entries_of(map_editor).transform_values(&:expired?)).to eq('name' => false, 'count' => true)
    end

    it 'tells whether any other source still has unexpired entries on the record, once saved' do
      record.forge! { record.expire_data_entries(business_directory) }
      expect(record.data_entries.without_source(business_directory).unexpired).to exist

      record.forge! { record.expire_data_entries(cadastre) }
      expect(record.data_entries.without_source(business_directory).unexpired).not_to exist
      expect(record.data_entries.without_source(business_directory)).to exist # the expired entries are kept
    end

    it 'leaves out entries marked for destruction, which the save destroys' do
      record.remove_data_entries(attribute_names: :name, sources: business_directory)
      record.expire_data_entries(business_directory)
      record.save!

      expect(entries_of(business_directory).transform_values(&:expired?)).to eq('count' => true, 'active' => true)
    end

    it 'drops the source an entry was waiting on when it expires the entry, and keeps the source of an expiry that has fired' do
      record.record_data_entries({ name: 'Renamed until the cadastre changes' }, map_editor, expires_on: cadastre, expires_when: :records)
      record.record_data_entries({ count: 2 }, map_editor, expires_on: business_directory)
      record.forge!
      record.forge! { record.record_data_entries({ count: 8 }, business_directory) } # fires the expiry of the map editor's count
      fired = entries_of(map_editor)['count'].expires_at
      events = []
      subscription = ActiveSupport::Notifications.subscribe(LaForge::DataEntry::CHANGED) { |*, payload| events << payload }

      record.expire_data_entries(map_editor)
      record.save!

      expect(entries_of(map_editor)['name']).to have_attributes(expired?: true, expires_on_source_id: nil, expires_when: 'changes')
      expect(entries_of(map_editor)['count']).to have_attributes(expires_at: fired, expires_on_source_id: business_directory.id)
      expect(events.sole).to include(attribute_name: 'name', expires_on_source_id: nil, expires_when: 'changes')
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    context 'with an attribute group' do
      let(:grouped) do
        Class.new(ActiveRecordMock) do
          def self.name = 'ActiveRecordMock'

          laforged attribute_groups: { listing: %i[name count] }
        end.find(record.id)
      end

      it "expires the source's whole group when one of its attributes is passed" do
        grouped.record_data_entries({ name: 'Grouped Name', count: 3 }, map_editor)
        grouped.forge! { grouped.expire_data_entries(map_editor, attributes: :count) }

        expect(grouped.data_entries.reload.with_source(map_editor).map(&:expired?)).to eq([true, true])
        expect(grouped.reload).to have_attributes(name: 'From Business Directory', count: 7)
      end
    end

    context 'with a belongs_to' do
      let(:parent) { ActiveRecordMock.create!(name: 'Parent') }

      it 'expires its reference columns' do
        record.record_data_entries({ subject: parent, name: 'Kept' }, map_editor)
        record.expire_data_entries(map_editor, attributes: :subject)
        record.save!

        expect(entries_of(map_editor).transform_values(&:expired?)).to eq('subject_id' => true, 'subject_type' => true, 'name' => false)
      end
    end

    it 'expires the entries of a record not saved yet, which its first save writes' do
      place = ActiveRecordMock.new(name: 'Unsaved')
      place.record_data_entries({ name: 'From Cadastre' }, cadastre)
      place.record_data_entries({ name: 'From Business Directory' }, business_directory)

      place.forge! { place.expire_data_entries(business_directory) }

      expect(place.reload.name).to eq('From Cadastre')
      expect(place.data_entries.with_source(business_directory).sole).to be_expired
    end

    it "expires an inactive source's entries, so they stay out of forging once it is active again" do
      business_directory.update!(active: false)
      record.forge! { record.expire_data_entries(business_directory) }
      business_directory.update!(active: true)

      record.forge!

      expect(record.reload).to have_attributes(name: 'From Cadastre', count: 5)
    end

    it 'raises for a name the model does not record, naming the call and the option, and expires nothing' do
      expect { record.expire_data_entries(business_directory, attributes: %i[name phone]) }
        .to raise_error(LaForge::InvalidAttributeName, 'ActiveRecordMock#expire_data_entries: ActiveRecordMock has no writer for phone. Pass an attribute it has a writer for')
      expect(record.data_entries.map(&:expires_at)).to all(be_nil)
    end

    it 'raises for an association LaForge does not track, saying how to track it' do
      expect { record.expire_data_entries(business_directory, attributes: :data_sources) }
        .to raise_error(LaForge::InvalidAttributeName, /ActiveRecordMock#expire_data_entries: ActiveRecordMock#data_sources is an association LaForge does not track. Declare it with `laforged associations:`, or leave it out of attributes:/)
    end

    it 'raises an ArgumentError, which InvalidAttributeName is' do
      expect { record.expire_data_entries(business_directory, attributes: :phone) }.to raise_error(ArgumentError)
    end

    it 'expires nothing for empty attributes, as removing and forging do' do
      record.expire_data_entries(business_directory, attributes: [])

      expect(record.data_entries.map(&:expires_at)).to all(be_nil)
    end
  end

  # How LaForge tells whether two values of an attribute are the same, which `match_by:` can decide for an attribute
  describe 'matching values' do
    let(:place_model) do
      Class.new(ActiveRecordMock) do
        def self.name = 'MatchedPlace'

        laforged match_by: { name: ->(value) { value&.strip&.downcase } }
      end
    end
    let(:place) { place_model.find(record.id) }

    before { stub_const('MatchedPlace', place_model) }

    it 'compares values as an entry reads once saved and loaded again, so nil matches only nil' do
      matcher = LaForge::ValueMatcher.for(ActiveRecordMock, :name)

      expect(matcher.matches?(:open, 'open')).to be(true)
      expect(matcher.matches?(Date.new(2026, 3, 1), '2026-03-01')).to be(true)
      expect(matcher.matches?(1, '1')).to be(false)
      expect(matcher.matches?(nil, nil)).to be(true)
      expect(matcher.matches?(nil, '')).to be(false)
      expect(matcher.match_value(:open)).to eq('open')
    end

    it "gives the attribute's match value from `match_by:`, in the value's stored form" do
      matcher = LaForge::ValueMatcher.for(MatchedPlace, :name)

      expect(matcher.match_value('Harbor Building')).to eq('harbor building')
      expect(matcher.matches?('Harbor Building', 'harbor building ')).to be(true)
      expect(matcher.matches?(:Harbor, 'harbor')).to be(true)
      expect(LaForge::ValueMatcher.for(MatchedPlace, :count).matches?(1, 2)).to be(false)
    end

    it 'lets `match_by:` decide how nil matches' do
      blank_model = Class.new(ActiveRecordMock) do
        def self.name = 'ActiveRecordMock'

        laforged match_by: { name: ->(value) { value.to_s.strip } }
      end

      expect(LaForge::ValueMatcher.for(blank_model, :name).matches?(nil, ' ')).to be(true)
    end

    it 'finds the matcher from a record, a model, or anything else that names the model' do
      entry = place.record_data_entries({ name: 'Harbor Building' }, cadastre).then { place.data_entries.first }
      entry.update!(record_type: 'MatchedPlace')

      [place, MatchedPlace, 'MatchedPlace', :matched_place, MatchedPlace.model_name, entry].each do |named|
        expect(LaForge::ValueMatcher.for(named, :name).matches?('Harbor', 'harbor')).to be(true)
      end
    end

    it 'raises for what it cannot match, saying what to pass' do
      expect { LaForge::ValueMatcher.for('Unknown', :name) }.to raise_error(ArgumentError, /"Unknown" names no laforged model. Pass a record, a model or a model's name/)
      expect { LaForge::ValueMatcher.for(LaForge::DataSource, :name) }.to raise_error(ArgumentError, /names no laforged model/)
      expect { LaForge::ValueMatcher.for(ActiveRecordMock, :nme) }.to raise_error(ArgumentError, /ActiveRecordMock has no attribute nme to match/)
    end

    it 'leaves what is recorded and forged as it is' do
      place.record_data_entries({ name: ' Harbor Building ' }, cadastre)
      place.forge!

      expect(place.reload.name).to eq(' Harbor Building ')
      expect(place.data_entries.sole.value).to eq(' Harbor Building ')
    end

    it 'compares a recording with what the source provided by match value, for an expiry on the source' do
      place.record_data_entries({ name: 'Harbor Building' }, cadastre)
      place.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor, expires_on: cadastre)
      place.save!

      place.reload.record_data_entries({ name: ' harbor building' }, cadastre)
      place.save!
      expect(place.data_entries.with_source(map_editor).sole.expired?).to be(false)
      expect(place.data_entries.with_source(cadastre).sole.value).to eq(' harbor building') # recorded as given

      place.reload.record_data_entries({ name: 'Harbor Hall' }, cadastre)
      place.save!
      expect(place.data_entries.with_source(map_editor).sole.expired?).to be(true)
    end

    it "still counts a source's first value, whatever its match value" do
      place.record_data_entries({ name: 'Renamed in the Map Editor' }, map_editor, expires_on: cadastre)
      place.save!

      place.reload.record_data_entries({ name: nil }, cadastre)
      place.save!

      expect(place.data_entries.with_source(map_editor).sole.expired?).to be(true)
    end

    it 'takes a match_by on an attribute with a setter that is not a column, and on an attribute of a group' do
      model = Class.new(ActiveRecordMock) do
        def self.name = 'ActiveRecordMock'

        def phone_number=(number); end

        laforged attribute_groups: { listing: %i[name count] }, match_by: { phone_number: ->(value) { value.to_s.delete('-') }, name: :downcase.to_proc }
      end

      expect(LaForge::ValueMatcher.for(model, :phone_number).matches?('555-0100', '5550100')).to be(true)
      expect(LaForge::ValueMatcher.for(model, :name).matches?('Harbor', 'harbor')).to be(true)
    end

    it 'raises when declared for what cannot be matched, saying what to declare' do
      declare = lambda do |**options|
        Class.new(ActiveRecordMock) { def self.name = 'ActiveRecordMock' }.laforged(**options)
      end
      downcase = ->(value) { value&.downcase }

      expect { declare.(match_by: { name: :downcase }) }.to raise_error(ArgumentError, /ActiveRecordMock match_by: name must be a proc taking one value and returning its match value, not :downcase/)
      expect { declare.(match_by: { parent: downcase }) }.to raise_error(ArgumentError, /ActiveRecordMock#parent is recorded as parent_id; declare match_by on parent_id instead/)
      expect { declare.(attribute_groups: { listing: %i[name count] }, match_by: { listing: downcase }) }
        .to raise_error(ArgumentError, /attribute group listing matches when every one of its attributes matches; declare match_by on name, count instead/)
    end

    context 'when a model declares `match_by:` for an attribute it does not have' do
      let(:misspelled_model) do
        Class.new(ActiveRecordMock) do
          def self.name = 'ActiveRecordMock'

          laforged match_by: { nme: ->(value) { value } }
        end
      end

      it 'raises at the first matcher for any of its attributes, not when declared' do
        expect { misspelled_model }.not_to raise_error
        expect { LaForge::ValueMatcher.for(misspelled_model, :name) }.to raise_error(ArgumentError, /ActiveRecordMock has no attribute nme to match/)
      end

      it 'raises at the first recording that compares values' do
        place = misspelled_model.find(record.id)
        place.record_data_entries({ name: 'Harbor Building' }, map_editor, expires_on: cadastre)
        place.save!
        place.record_data_entries({ name: 'Harbor Building' }, cadastre)
        place.save!

        expect { place.reload.record_data_entries({ name: 'Harbor Building' }, cadastre) }.to raise_error(ArgumentError, /ActiveRecordMock has no attribute nme to match/)
      end
    end

    it 'checks the attributes of a `match_by:` once per model, and again when another `laforged` call adds to it' do
      model = Class.new(ActiveRecordMock) do
        def self.name = 'ActiveRecordMock'

        laforged match_by: { name: :downcase.to_proc }
      end
      allow(LaForge::ValueMatcher).to receive(:assert_attribute!).and_call_original

      matcher = model.laforge.value_matcher(:name)
      expect(model.laforge.value_matcher(:name)).to be(matcher)
      expect(LaForge::ValueMatcher).to have_received(:assert_attribute!).once

      model.laforged match_by: { count: :to_s.to_proc }
      expect(model.laforge.value_matcher(:name).match_value('Harbor')).to eq('harbor')
      expect(LaForge::ValueMatcher).to have_received(:assert_attribute!).exactly(3).times
    end

    it 'takes a match_by on a setter defined below `laforged`' do
      model = Class.new(ActiveRecordMock) do
        def self.name = 'ActiveRecordMock'

        laforged match_by: { phone_number: ->(value) { value.to_s.delete('-') } }

        def phone_number=(number); end
      end

      expect(LaForge::ValueMatcher.for(model, :phone_number).matches?('555-0100', '5550100')).to be(true)
    end

    # The model's own connection goes nowhere, so anything that reaches for a database while it loads raises
    context 'when a model loads without a database' do
      self.use_transactional_tests = false # a test transaction connects to each new connection pool, to begin a transaction on it

      let(:unreachable_base) do
        stub_const('UnreachableRecord', Class.new(ActiveRecord::Base) { self.abstract_class = true })
        UnreachableRecord.tap { |base| base.establish_connection(adapter: 'mysql2', host: '127.0.0.1', port: 1, database: 'none') }
      end

      after { ActiveRecord::Base.connection_handler.remove_connection_pool('UnreachableRecord') }

      it 'declares `match_by:` without querying, and reaches for the database at the first matcher' do
        model = Class.new(unreachable_base) do
          def self.name = 'UnreachablePlace'

          belongs_to :parent, class_name: 'UnreachablePlace', optional: true
          laforged match_by: { name: ->(value) { value }, nme: ->(value) { value } }
        end

        expect(model.laforge.match_by.keys).to eq(%w[name nme])
        expect { LaForge::ValueMatcher.for(model, :name) }.to raise_error(ActiveRecord::ConnectionNotEstablished)
      end

      it 'still raises at declaration for what needs no database' do
        declare = lambda do |**options|
          Class.new(unreachable_base) do
            def self.name = 'UnreachablePlace'

            belongs_to :parent, class_name: 'UnreachablePlace', optional: true
            has_many :notes, class_name: 'UnreachablePlace'
          end.laforged(**options)
        end

        expect { declare.(match_by: { parent: ->(value) { value } }) }.to raise_error(ArgumentError, /recorded as parent_id/)
        expect { declare.(match_by: { notes: ->(value) { value } }) }.to raise_error(ArgumentError, /UnreachablePlace has no attribute notes to match/)
      end

      context 'with tracked associations' do
        # Defines the map models on the unreachable connection, named as `constantize` finds them
        def define_model(name, superclass = unreachable_base, &body)
          stub_const(name, Class.new(superclass)).tap { |model| model.class_eval(&body) if body }
        end

        before do
          define_model('UnreachableCategory')
          define_model('UnreachablePlaceCategory') do
            belongs_to :unreachable_place
            belongs_to :unreachable_category
          end
          define_model('UnreachableOpeningHour') { belongs_to :unreachable_place }
          define_model('UnreachableUnit') { belongs_to :unreachable_tenant }
          define_model('UnreachableTenant') do # a member that tracks an association of its own
            belongs_to :occupiable, polymorphic: true, inverse_of: :unreachable_tenants
            has_many :unreachable_units
            laforged associations: { unreachable_units: { key: :code } }
          end
          define_model('UnreachableParcelLink') do
            belongs_to :unreachable_place
            belongs_to :parcel, polymorphic: true
          end
          define_model('UnreachableMarker') { belongs_to :unreachable_place }
          define_model('UnreachableSpecialMarker', UnreachableMarker) # single table inheritance
          define_model('UnreachableSign') do
            self.primary_key = :code
            belongs_to :unreachable_place
          end
          define_model('UnreachableLot') do
            self.primary_key = %i[unreachable_place_id number]
            belongs_to :unreachable_place
          end
          define_model('UnreachableZone') do
            query_constraints :unreachable_place_id, :id
            belongs_to :unreachable_place
            belongs_to :unreachable_category
          end
          define_model('UnreachableCategoryRecord') do # its primary key is also its foreign key to a category
            self.primary_key = :unreachable_category_id
            belongs_to :unreachable_place
            belongs_to :unreachable_category
          end
        end

        let(:place) { define_place }

        def define_place
          define_model('UnreachablePlace') do
            has_many :unreachable_place_categories, -> { order(:position) }
            has_many :unreachable_categories, through: :unreachable_place_categories
            has_many :unreachable_opening_hours, -> { order(:weekday) }
            has_many :recent_hours, ->(place) { where(updated_at: place.updated_at..) }, class_name: 'UnreachableOpeningHour'
            has_many :keyed_hours, class_name: 'UnreachableOpeningHour'
            has_many :spare_hours, class_name: 'UnreachableOpeningHour'
            has_many :unreachable_tenants, as: :occupiable, inverse_of: :occupiable
            has_many :numbered_tenants, class_name: 'UnreachableTenant', as: :occupiable, primary_key: :number
            has_one :unreachable_parcel_link, -> { order(:position) }
            has_one :first_parcel_link, class_name: 'UnreachableParcelLink'
            has_one :unreachable_special_marker
            has_many :unreachable_signs
            has_many :unreachable_lots
            has_many :unreachable_zones
            has_many :unreachable_category_records
            has_many :composite_hours, class_name: 'UnreachableOpeningHour', foreign_key: %i[unreachable_place_id weekday]
          end
        end

        it 'declares each kind of tracked association without querying' do
          place.laforged associations: {
            unreachable_place_categories: {},
            unreachable_opening_hours: { tombstone_matcher: ->(_hour, tombstones) { tombstones.first } },
            recent_hours: { order_column: false },
            unreachable_tenants: { key: :registration_number, order_column: :position },
            numbered_tenants: { key: :registration_number },
            unreachable_parcel_link: {},
            first_parcel_link: { order_column: :position },
            unreachable_special_marker: {},
            unreachable_signs: { tombstone_matcher: ->(*) {} },
            unreachable_lots: {},
            unreachable_zones: {},
            unreachable_category_records: { tombstone_matcher: ->(*) {} }
          }, attribute_groups: { hours: %i[opens closes] }, match_by: { name: ->(value) { value } }, ruleset_selector: :region, skip_record_levels: :follows_model_order?
          place.laforged associations: { keyed_hours: { key: %i[weekday opens] } } # a second call
          shop = define_model('UnreachableShop', place)
          shop.laforged associations: { spare_hours: { key: :weekday } } # a subclass's call

          expect(place.laforge.declared_associations.keys).to eq(%w[unreachable_place_categories unreachable_opening_hours recent_hours unreachable_tenants numbered_tenants
                                                                     unreachable_parcel_link first_parcel_link unreachable_special_marker unreachable_signs unreachable_lots
                                                                     unreachable_zones unreachable_category_records keyed_hours])
          expect(shop.laforge.declared_associations.keys.last).to eq('spare_hours')
          expect(UnreachableTenant.laforge.declared_associations.keys).to eq(%w[unreachable_units])
          expect(UnreachableSpecialMarker.laforge.declared_associations).to be_empty
        end

        it 'declares an owner with query_constraints without querying' do
          region = define_model('UnreachableRegion') do
            query_constraints :number, :id
            has_many :unreachable_opening_hours, primary_key: :id, foreign_key: :unreachable_place_id
          end
          region.laforged associations: { unreachable_opening_hours: { key: :weekday } }

          expect(region.laforge.declared_associations.keys).to eq(%w[unreachable_opening_hours])
        end

        it 'reaches for the database at the first use of a tracked association, and when declarations are verified' do
          place.laforged associations: { unreachable_place_categories: {}, unreachable_tenants: { order_column: :position } }

          expect { place.laforge.associations }.to raise_error(ActiveRecord::ConnectionNotEstablished)
          expect { place.laforge.association(:unreachable_tenants) }.to raise_error(ActiveRecord::ConnectionNotEstablished)
          expect { LaForge.verify_declarations!(place) }.to raise_error(ActiveRecord::ConnectionNotEstablished)
        end

        it 'still raises at declaration for what needs no database' do
          declare = ->(**options) { define_place.laforged(**options) }

          expect { declare.(associations: :unreachable_categories) }.to raise_error(ArgumentError, /track its join association instead/)
          expect { declare.(associations: :nothing) }.to raise_error(ArgumentError, /has no association named nothing/)
          expect { declare.(associations: :composite_hours) }.to raise_error(ArgumentError, /composite_hours links its members by a composite key/)
          expect { declare.(associations: { unreachable_parcel_link: { tombstone_matcher: ->(*) {} } }) }.to raise_error(ArgumentError, /it is a has_one/)
          expect { declare.(associations: { unreachable_opening_hours: { tombstone_matcher: :first } }) }.to raise_error(ArgumentError, /must respond to call/)
          expect { declare.(attribute_groups: { hours: %i[opens] }) }.to raise_error(ArgumentError, /a group needs at least two/)
          expect { declare.(ruleset_selector: 'region') }.to raise_error(ArgumentError, /takes a method name/)
          expect { declare.(skip_record_levels: ->(place) { place }) }.to raise_error(ArgumentError, /does not take two arguments/)
          expect { define_place.tap { |model| model.define_method(:forge) {} }.laforged }.to raise_error(ArgumentError, /already defines #forge/)
        end
      end
    end
  end

  # A change that should hold until a source agrees with it, rather than until the source provides something else
  describe 'expiring a change when it matches a source' do
    include ActiveSupport::Testing::TimeHelpers

    let(:correction) { record.data_entries.with_source(map_editor).sole }
    let(:grouped_model) do
      Class.new(ActiveRecordMock) do
        def self.name = 'ActiveRecordMock'

        laforged attribute_groups: { listing: %i[name count] }
      end
    end

    # Records the value from the source, and saves
    def record_and_save(subject, values, source, **options)
      subject.record_data_entries(values, source, **options)
      subject.save!
    end

    before { record_and_save(record, { name: 'From Cadastre' }, cadastre) }

    it "holds a change until the source provides a value that matches it, then falls back, keeping the row" do
      record_and_save(record, { name: 'Harbor Building' }, map_editor, expires_on: cadastre, expires_when: :matches)
      record_and_save(record.reload, { name: 'Harbour Building' }, cadastre) # a different value, which ends a :changes expiry
      record.forge!
      expect(record.reload.name).to eq('Harbor Building')
      expect(correction).to have_attributes(expires_at: nil, expires_when: 'matches', expires_on_source: cadastre)

      recorded_at = travel_to(Time.utc(2030, 1, 1)) do
        record_and_save(record.reload, { name: 'Harbor Building' }, cadastre)
        Time.current
      end
      record.forge!

      expect(correction.reload).to have_attributes(value: 'Harbor Building', expires_at: recorded_at, expires_when: 'matches', expires_on_source: cadastre)
    end

    it 'keeps the trigger of an expiry on a source at :changes by default' do
      record_and_save(record, { name: 'Harbor Building' }, map_editor, expires_on: cadastre)
      record_and_save(record, { name: 'Harbor Hall' }, map_editor, expires_on: cadastre, expires_when: :changes)
      expect(correction.expires_when).to eq('changes')

      record_and_save(record.reload, { name: 'Harbor Hall' }, cadastre) # differs from the source's own entry
      expect(correction.reload.expired?).to be(true)
    end

    it 'checks each time the source records, the same value included' do
      record_and_save(record, { name: 'Harbor Building' }, map_editor, expires_on: cadastre, expires_when: :matches)
      correction.update_columns(value: 'From Cadastre') # brought in line outside LaForge

      record_and_save(record.reload, { name: 'From Cadastre' }, cadastre)

      expect(correction.reload.expired?).to be(true)
    end

    it 'expires a change that already matches at its own recorded time, publishing the trigger with it' do
      events = []
      subscription = ActiveSupport::Notifications.subscribe(LaForge::DataEntry::CHANGED) { |*, payload| events << payload.slice(:value, :expires_at, :expires_when) }

      record_and_save(record, { name: 'From Cadastre' }, map_editor, expires_on: cadastre, expires_when: :matches)
      ActiveSupport::Notifications.unsubscribe(subscription)

      expect(correction).to have_attributes(expires_at: correction.recorded_at, expires_when: 'matches')
      expect(events).to eq([{ value: 'From Cadastre', expires_at: correction.expires_at, expires_when: 'matches' }])
    end

    it 'compares with the source on an unsaved record too' do
      place = ActiveRecordMock.new
      place.record_data_entries({ name: 'From Cadastre' }, cadastre)
      place.record_data_entries({ name: 'From Cadastre' }, map_editor, expires_on: cadastre, expires_when: :matches)

      expect(place.data_entries.find { |entry| entry.source == map_editor }.expired?).to be(true)
    end

    it 'finds no match with a source that has no entry, even for nil, and counts its first value only if it matches' do
      record_and_save(record, { count: nil, active: false }, map_editor, expires_on: cadastre, expires_when: :matches)
      expect(record.data_entries.with_source(map_editor).map(&:expired?)).to eq([false, false])

      record_and_save(record.reload, { count: nil, active: true }, cadastre)

      expect(record.data_entries.with_source(map_editor).to_h { |entry| [entry.attribute_name, entry.expired?] }).to eq('count' => true, 'active' => false)
    end

    it "finds no match with a source whose entry is expired or marked for destruction" do
      record.data_entries.with_source(cadastre).sole.update!(expires_at: 1.day.ago)
      record_and_save(record.reload, { name: 'From Cadastre' }, map_editor, expires_on: cadastre, expires_when: :matches)
      expect(correction.expired?).to be(false)

      record.data_entries.with_source(cadastre).sole.update!(expires_at: nil)
      record.reload.remove_data_entries(sources: cadastre)
      record.record_data_entries({ name: 'From Cadastre' }, map_editor, expires_on: cadastre, expires_when: :matches, expires_at: 1.day.from_now)

      expect(record.data_entries.find { |entry| entry.source == map_editor }).to have_attributes(expired?: false)
    end

    it "compares match values from `match_by:`" do
      place_model = Class.new(ActiveRecordMock) do
        def self.name = 'ActiveRecordMock'

        laforged match_by: { name: ->(value) { value&.strip&.downcase } }
      end
      place = place_model.find(record.id)
      record_and_save(place, { name: 'Harbor Building' }, map_editor, expires_on: cadastre, expires_when: :matches)

      record_and_save(place.reload, { name: ' harbor building' }, cadastre)

      expect(place.data_entries.with_source(map_editor).sole).to have_attributes(value: 'Harbor Building', expired?: true)
    end

    it 'only asks whether the record has an expiry on a source when no rule has one, without loading its rules' do
      place = ActiveRecordMock.find(record.id)
      queries = []
      subscriber = ActiveSupport::Notifications.subscribe('sql.active_record') { |*, payload| queries << payload[:sql] }

      place.record_data_entries({ name: 'From Cadastre' }, cadastre)

      ActiveSupport::Notifications.unsubscribe(subscriber)
      expect(queries.grep(/laforge_precedence_rules/)).to contain_exactly(match(/SELECT 1 AS one/))
      expect(place.precedence_rules).not_to be_loaded
    end

    it 'compares a value recorded for the first time as it reads once saved' do
      record_and_save(record, { name: :'From Cadastre' }, map_editor, expires_on: cadastre, expires_when: :matches)

      expect(correction.expired?).to be(true)
    end

    it 'ends the change at whichever comes first of the time and the match' do
      expires_at = 1.week.from_now
      record_and_save(record, { name: 'Harbor Building', count: 3 }, map_editor, expires_on: cadastre, expires_when: :matches, expires_at: expires_at)
      record_and_save(record.reload, { name: 'Harbor Building' }, cadastre)

      entries = record.data_entries.with_source(map_editor).index_by(&:attribute_name)
      expect(entries['name'].expires_at).to be_within(1.minute).of(Time.current)
      expect(entries['count'].expires_at).to be_within(1.second).of(expires_at)
      travel_to(2.weeks.from_now) { expect(entries['count'].expired?).to be(true) }
    end

    it 'compares a belongs_to by its foreign key' do
      parent = ActiveRecordMock.create!(name: 'Parent')
      record_and_save(record, { parent: parent }, map_editor, expires_on: cadastre, expires_when: :matches)
      record_and_save(record.reload, { parent: parent }, cadastre)

      expect(record.data_entries.with_source(map_editor).sole).to have_attributes(attribute_name: 'parent_id', expired?: true)
    end

    it 'takes a wrapper, which keeps the trigger on what it wraps' do
      record_and_save(record, { name: LaForge.with_settings('Harbor Building', expires_on: cadastre, expires_when: :matches), count: LaForge.with_settings(3, expires_on: cadastre) }, map_editor)

      expect(record.data_entries.with_source(map_editor).pluck(:attribute_name, :expires_when)).to contain_exactly(['name', 'matches'], ['count', 'changes'])
    end

    it 'makes the change again when the trigger changes, and clears it when the expiry is left out' do
      travel_to(Time.utc(2030, 1, 1)) { record_and_save(record, { name: 'Harbor Building' }, map_editor, expires_on: cadastre) }
      travel_to(Time.utc(2030, 1, 2)) { record_and_save(record.reload, { name: 'Harbor Building' }, map_editor, expires_on: cadastre, expires_when: :matches) }
      expect(correction).to have_attributes(recorded_at: Time.utc(2030, 1, 2), expires_when: 'matches')

      record_and_save(record.reload, { name: 'Harbor Building' }, map_editor)

      expect(correction.reload).to have_attributes(expires_on_source_id: nil, expires_when: 'changes')
    end

    it 'keeps an expired change expired when it is recorded again and still matches, at the new recording' do
      travel_to(Time.utc(2030, 1, 1)) { record_and_save(record, { name: 'From Cadastre' }, map_editor, expires_on: cadastre, expires_when: :matches) }
      travel_to(Time.utc(2030, 1, 2)) { record_and_save(record.reload, { name: 'From Cadastre' }, map_editor, expires_on: cadastre, expires_when: :matches) }

      expect(correction).to have_attributes(recorded_at: Time.utc(2030, 1, 2), expires_at: Time.utc(2030, 1, 2))
    end

    context 'on an attribute group' do
      let(:grouped) { grouped_model.find(record.id) }

      before do
        record_and_save(grouped, { name: 'From Cadastre', count: 5 }, cadastre)
        record_and_save(grouped, { name: 'Harbor Building', count: 9 }, map_editor, expires_on: cadastre, expires_when: :matches)
      end

      it 'matches when every attribute of the group matches' do
        record_and_save(grouped.reload, { name: 'Harbor Building', count: 5 }, cadastre)
        expect(grouped.data_entries.with_source(map_editor).map(&:expired?)).to eq([false, false])

        record_and_save(grouped.reload, { name: 'Harbor Building', count: 9 }, cadastre)

        expect(grouped.data_entries.with_source(map_editor).map(&:expired?)).to eq([true, true])
      end

      it "compares the group as recorded, not one attribute at a time against the source's earlier values" do
        record_and_save(grouped.reload, { name: 'From Cadastre', count: 9 }, cadastre)
        record_and_save(grouped.reload, { name: 'Harbor Building', count: 5 }, cadastre) # the name now matches, and the old count did

        expect(grouped.data_entries.with_source(map_editor).map(&:expired?)).to eq([false, false])
      end

      it "expires a precedence rule on the group the same way, comparing its source's entries" do
        grouped.update_precedence_order([map_editor], attribute: :listing, expires_on: cadastre, expires_when: :matches)
        grouped.save!
        record_and_save(grouped.reload, { name: 'Harbor Building', count: 9 }, cadastre)

        expect(grouped.precedence_rules.sole.expired?).to be(true)
      end

      it "raises for a rule whose source has no entry for one of the group's attributes" do
        grouped.data_entries.with_source(map_editor).with_attribute(:count).delete_all

        expect { grouped.reload.update_precedence_order([map_editor], attribute: :listing, expires_on: cadastre, expires_when: :matches) }
          .to raise_error(ArgumentError, /ActiveRecordMock#listing: map_editor provides no value for count on this record/)
      end
    end

    context 'on a precedence rule' do
      before { record_and_save(record, { name: 'Harbor Building' }, map_editor) }

      it "compares the entry of the rule's source for the same record and attribute" do
        record.update_precedence_order([map_editor], attribute: :name, expires_on: cadastre, expires_when: :matches)
        record.save!
        expect(record.precedence_rules.sole).to have_attributes(expires_at: nil, expires_when: 'matches')

        record_and_save(record.reload, { name: 'Harbour Building' }, cadastre)
        expect(record.precedence_rules.sole.expired?).to be(false)

        record_and_save(record.reload, { name: 'Harbor Building' }, cadastre)
        expect(record.precedence_rules.sole.expired?).to be(true)
      end

      it "expires when the value of the rule's source comes to match" do
        record.update_attribute_source_precedence(:name, map_editor, 5, expires_on: cadastre, expires_when: :matches)

        record_and_save(record.reload, { name: 'From Cadastre' }, map_editor)

        expect(record.precedence_rules.sole.expired?).to be(true)
      end

      context "with another change whose match nothing has checked yet, as `LaForge.merge` can leave one" do
        let(:waiting) { record.data_entries.find { |entry| entry.source_id == map_editor.id } }

        before do
          record_and_save(record, { name: 'Harbor Hall' }, map_editor, expires_on: cadastre, expires_when: :matches)
          record_and_save(record, { name: 'Harbor Hall' }, business_directory)
          LaForge::DataEntry.where(source: cadastre).update_all(value: 'Harbor Hall')
          record.reload
        end

        it 'update_attribute_source_precedence checks only the rule it saves' do
          record.update_attribute_source_precedence(:name, cadastre, 5, expires_on: business_directory, expires_when: :matches)

          expect(waiting.expires_at).to be_nil
          expect(record.precedence_rules.sole.expired?).to be(true)
        end

        it 'update_precedence_order checks only the rules it sets' do
          record.update_precedence_order([cadastre], attribute: :name, expires_on: business_directory, expires_when: :matches)

          expect(waiting.expires_at).to be_nil
          expect(record.precedence_rules.sole.expired?).to be(true)
        end
      end

      it 'expires a rule that already matches at its own recorded time' do
        record_and_save(record, { name: 'From Cadastre' }, map_editor)
        record.update_attribute_source_precedence(:name, map_editor, 5, expires_on: cadastre, expires_when: :matches)

        expect(record.reload.precedence_rules.sole).to have_attributes(expires_when: 'matches')
        expect(record.precedence_rules.sole.expires_at).to eq(record.precedence_rules.sole.recorded_at)
      end

      it 'expires a precedence passed while recording with the entry it keeps on top' do
        record_and_save(record, { name: 'Harbor Hall' }, map_editor, precedence: 100, expires_on: cadastre, expires_when: :matches)
        record_and_save(record.reload, { name: 'Harbor Hall' }, cadastre)

        expect(correction.expired?).to be(true)
        expect(record.precedence_rules.sole).to have_attributes(expired?: true, expires_when: 'matches')
      end

      it 'raises when the source has no entry for the attribute, naming both, and sets nothing' do
        expect { record.update_precedence_order([map_editor, business_directory], attribute: :name, expires_on: cadastre, expires_when: :matches) }
          .to raise_error(ArgumentError, /ActiveRecordMock#name: business_directory provides no value for name on this record.*Record a value from that source first, or leave out expires_when:/)
        expect { record.update_attribute_source_precedence(:count, map_editor, 5, expires_on: cadastre, expires_when: :matches) }
          .to raise_error(ArgumentError, /ActiveRecordMock#count: map_editor provides no value for count on this record/)
        expect(record.precedence_rules).to be_empty
      end

      it 'raises for a rule on the source it would compare with' do
        expect { record.update_precedence_order([map_editor, cadastre], attribute: :name, expires_on: cadastre, expires_when: :matches) }
          .to raise_error(ArgumentError, /ActiveRecordMock#name: expires_when: :matches compares each source's value with that of expires_on:, which is one of these sources.*Leave that source out/)
      end

      it "leaves a rule whose source's entry has gone waiting" do
        record.update_attribute_source_precedence(:name, map_editor, 5, expires_on: cadastre, expires_when: :matches)
        record.data_entries.with_source(map_editor).sole.destroy!

        record_and_save(record.reload, { name: 'Harbor Building' }, cadastre)

        expect(record.precedence_rules.sole.expired?).to be(false)
      end
    end

    it 'raises for a trigger it cannot use, saying what to pass' do
      expect { record.record_data_entries({ name: 'Renamed' }, map_editor, expires_when: :matches) }
        .to raise_error(ArgumentError, /Recording ActiveRecordMock: expires_when: says when an expiry on a source fires, so it needs expires_on:. Pass the source as expires_on:, or leave out expires_when:/)
      expect { record.record_data_entries({ name: 'Renamed' }, map_editor, expires_at: 1.week.from_now, expires_when: :changes) }.to raise_error(ArgumentError, /so it needs expires_on:/)
      expect { record.record_data_entries({ name: 'Renamed' }, map_editor, expires_on: cadastre, expires_when: :agrees) }.to raise_error(ArgumentError, /expires_when: must be :changes, :matches or :records, not :agrees/)
      expect { LaForge.with_settings('Renamed', expires_when: :matches) }.to raise_error(ArgumentError, /LaForge.with_settings: expires_when: says when an expiry on a source fires/)
      expect { record.update_precedence_order([], attribute: :name, expires_on: cadastre, expires_when: :matches) }.to raise_error(ArgumentError, /with no sources removes it/)
      expect { record.update_attribute_source_precedence(:name, cadastre, nil, expires_when: :matches) }.to raise_error(ArgumentError, /with a nil precedence removes it/)
    end
  end

  # A change that should hold until a source next provides the attribute, whatever it provides
  describe 'expiring a change on any value from a source' do
    include ActiveSupport::Testing::TimeHelpers

    let(:correction) { record.data_entries.with_source(map_editor).sole }

    # Records the value from the source at the time, and saves
    def record_at(time, values, source, subject: record.reload, **options)
      travel_to(time) do
        subject.record_data_entries(values, source, **options)
        subject.save!
      end
    end

    before do
      record_at(Time.utc(2030, 1, 1), { name: 'From Cadastre' }, cadastre)
      record_at(Time.utc(2030, 1, 2), { name: 'Harbor Building' }, map_editor, expires_on: cadastre, expires_when: :records)
    end

    it 'expires it when the same value is recorded again' do
      expect(correction).to have_attributes(expires_at: nil, expires_when: 'records', expires_on_source: cadastre)

      record_at(Time.utc(2030, 1, 3), { name: 'From Cadastre' }, cadastre)

      expect(correction.reload).to have_attributes(value: 'Harbor Building', expires_at: Time.utc(2030, 1, 3), expires_when: 'records', expires_on_source: cadastre)
    end

    it 'expires it on a different value, and on one that matches' do
      record_at(Time.utc(2030, 1, 3), { name: 'Harbor Building' }, cadastre)
      expect(correction.reload.expires_at).to eq(Time.utc(2030, 1, 3))

      record_at(Time.utc(2030, 1, 4), { name: 'Harbor Hall' }, map_editor, expires_on: cadastre, expires_when: :records)
      record_at(Time.utc(2030, 1, 5), { name: 'Pier Hall' }, cadastre)
      expect(correction.reload.expires_at).to eq(Time.utc(2030, 1, 5))
    end

    it "expires it on the source's first entry for the attribute" do
      geocoder = LaForge::DataSource.create!(key: 'geocoder', precedence: 1000)
      record_at(Time.utc(2030, 1, 2), { count: 3 }, map_editor, expires_on: geocoder, expires_when: :records)

      record_at(Time.utc(2030, 1, 3), { count: 4 }, geocoder)

      expect(record.data_entries.with_source(map_editor).with_attribute(:count).sole.expires_at).to eq(Time.utc(2030, 1, 3))
    end

    it 'leaves it waiting on a value recorded before the change, and on another attribute' do
      record_at(Time.utc(2030, 1, 3), { count: 1 }, cadastre)

      expect(correction.reload.expires_at).to be_nil
    end

    it 'keeps the first time it fired when the source provides values again' do
      record_at(Time.utc(2030, 1, 3), { name: 'From Cadastre' }, cadastre)
      record_at(Time.utc(2030, 1, 4), { name: 'From Cadastre' }, cadastre)

      expect(correction.reload.expires_at).to eq(Time.utc(2030, 1, 3))
    end

    it 'expires an attribute group on a recording of the group' do
      grouped_model = Class.new(ActiveRecordMock) do
        def self.name = 'ActiveRecordMock'

        laforged attribute_groups: { listing: %i[name count] }
      end
      place = grouped_model.find(record.id)
      place.data_entries.destroy_all
      record_at(Time.utc(2030, 1, 3), { name: 'Harbor', count: 1 }, map_editor, subject: place, expires_on: cadastre, expires_when: :records)

      record_at(Time.utc(2030, 1, 4), { name: 'Harbor', count: 1 }, cadastre, subject: place)

      expect(place.data_entries.with_source(map_editor).map(&:expires_at)).to eq([Time.utc(2030, 1, 4)] * 2)
    end

    it "expires a precedence rule on a recording of its attribute from its `expires_on:` source" do
      travel_to(Time.utc(2030, 1, 3)) { record.reload.update_attribute_source_precedence(:name, map_editor, 100, expires_on: cadastre, expires_when: :records) }

      record_at(Time.utc(2030, 1, 4), { count: 1 }, cadastre)
      expect(record.precedence_rules.sole.reload.expires_at).to be_nil

      record_at(Time.utc(2030, 1, 5), { name: 'From Cadastre' }, cadastre)
      expect(record.precedence_rules.sole.reload).to have_attributes(expires_at: Time.utc(2030, 1, 5), expires_when: 'records')
    end
  end

  describe 'data sources' do
    it 'requires a unique precedence and a case-insensitively unique key' do
      expect(LaForge::DataSource.new(key: 'Other', precedence: business_directory.precedence)).not_to be_valid
      expect(LaForge::DataSource.new(key: 'Business_Directory', precedence: 99)).not_to be_valid
      expect(LaForge::DataSource.new(key: 'Other')).not_to be_valid
    end

    it 'stores the global precedence as a precedence rule, unique among global rules in the database too' do
      expect(LaForge::PrecedenceRule.global.find_by!(source: cadastre).precedence).to eq(31)
      expect { LaForge::PrecedenceRule.create!(source: map_editor, record_type: 'ActiveRecordMock', precedence: 31) }.not_to raise_error
      expect { LaForge::DataSource.new(key: 'Duplicate', precedence: 31).save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
      expect(LaForge::DataSource.exists?(key: 'Duplicate')).to be(false)
    end

    it 'reorders sources by updating their precedence' do
      expect(LaForge::DataSource.maximum_precedence).to be >= 33

      [cadastre, business_directory, map_editor].each { |source| source.update!(precedence: source.precedence + 1000) }

      expect(LaForge::DataSource.where(id: [cadastre, business_directory, map_editor]).by_precedence.map(&:precedence)).to eq([1033, 1032, 1031])
    end

    it 'accepts a source as a record, an id, or a key as a String or Symbol wherever one is expected' do
      [business_directory, business_directory.id, 'business_directory', :business_directory].each_with_index do |source, index|
        record.record_data_entries({ count: index }, source)
      end

      expect(record.data_entries.map(&:source_id)).to eq([business_directory.id])
      expect(record.data_entries.first.value).to eq(3)
    end

    it 'stores a key given as a Symbol as its String, and finds the source by either' do
      geocoder = LaForge::DataSource.create!(key: :geocoder, precedence: 34)

      expect(geocoder.reload.key).to eq('geocoder')
      expect(LaForge::DataSource.find_by_key(:geocoder)).to eq(geocoder)
      expect(LaForge::DataSource.where(key: :geocoder)).to eq([geocoder])
      expect(LaForge::DataSource.new(key: 'Geocoder', precedence: 35)).not_to be_valid
    end

    describe 'with keys given as Symbols' do
      it 'records, inspects and removes entries' do
        record.record_data_entries({ name: 'From Cadastre', count: 5 }, :cadastre)
        record.record_data_entry(:name, 'From Map Editor', :map_editor, expires_on: :cadastre)
        record.save!

        expect(record.data_source_keys).to contain_exactly('cadastre', 'map_editor')
        expect(record.data_source?(:map_editor)).to be(true)
        expect(record.data_entries.with_source(:map_editor).sole.expires_on_source_id).to eq(cadastre.id)
        expect(LaForge::DataEntry.without_source(%i[cadastre map_editor]).where(record: record)).to be_empty
        expect(ActiveRecordMock.with_attribute_with_source(:count, :cadastre)).to eq([record])
        expect(record.forge_attributes(except_sources: :map_editor)).to include('name' => 'From Cadastre')

        record.forge! { record.remove_data_entries(sources: :map_editor) }
        expect(record.reload.name).to eq('From Cadastre')
      end

      it 'sets precedence rules and orders' do
        record.record_data_entries({ name: 'From Cadastre' }, :cadastre)
        record.record_data_entries({ name: 'From Business Directory' }, :business_directory)
        record.update_attribute_source_precedence(:name, :cadastre, 5)
        record.forge!
        expect(record.reload.name).to eq('From Cadastre')

        record.update_precedence_order(%i[business_directory cadastre], attribute: :name)
        record.forge!
        expect(record.reload.name).to eq('From Business Directory')

        ActiveRecordMock.update_precedence_order(%i[cadastre business_directory])
        LaForge.update_precedence_order(%i[cadastre map_editor business_directory])
        expect(LaForge::DataSource.by_precedence.first(3)).to eq([cadastre, map_editor, business_directory])

        LaForge.update_source_precedence(:business_directory, 999)
        expect(business_directory.reload.precedence).to eq(999)
      end
    end
  end

  # `laforged` reads no database, so a model loads before its database exists. The checks that need the database run at
  # first use, or when an application asks for them.
  describe 'verifying declarations' do
    # Declares a model on the places table with each kind of tracked association, passing `options` to `laforged`
    def declare_place(name, **options)
      stub_const(name, Class.new(ActiveRecord::Base)).tap do |model|
        model.table_name = 'places'
        model.has_many :place_categories, -> { order(:position) }, foreign_key: :place_id
        model.has_many :ordered_place_categories, class_name: 'PlaceCategory', foreign_key: :place_id
        model.has_many :tenants, as: :occupiable
        model.has_many :keyed_tenants, class_name: 'Tenant', as: :occupiable
        model.has_one :marker, as: :markable
        model.laforged(**options)
      end
    end

    let(:every_kind) do
      {
        associations: {
          place_categories: {},
          ordered_place_categories: { order_column: :position },
          tenants: { tombstone_matcher: ->(_tenant, tombstones) { tombstones.first } },
          keyed_tenants: { key: :registration_number, tombstone_matcher: nil },
          marker: {}
        },
        attribute_groups: { location: %i[region number] },
        match_by: { name: ->(value) { value } },
        ruleset_selector: :region,
        skip_record_levels: ->(_place, attribute_name) { attribute_name == 'name' }
      }
    end

    it 'declares every kind of association without a query, schema queries included, when the database exists' do
      ActiveRecord::Base.connection_pool.schema_cache.clear!
      queries = []
      ActiveSupport::Notifications.subscribed(->(*, payload) { queries << payload[:sql] }, 'sql.active_record') do
        declare_place('CountedPlace', **every_kind)
      end

      expect(queries).to be_empty
    end

    it 'raises for a tracked association only the database shows is declared wrong at the first recording or forge on the model, whatever the operation' do
      broken = {
        /OrderedPlace#ordered_place_categories order_column: "rank" is not a column/ => ['OrderedPlace', { ordered_place_categories: { order_column: :rank } }],
        /KeyedPlace#keyed_tenants does not use a tombstone_matcher: its members are keyed by registration_number/ =>
          ['KeyedPlace', { keyed_tenants: { key: :registration_number, tombstone_matcher: ->(*) {} } }],
        /JoinedPlace#place_categories does not use a tombstone_matcher: its members are keyed by category_id/ => ['JoinedPlace', { place_categories: { tombstone_matcher: ->(*) {} } }]
      }

      broken.each do |message, (name, associations)|
        model = declare_place(name, associations: associations)
        place = model.create!(name: 'Harbor Building')
        association = associations.keys.first
        operations = {
          record_data_entries: -> { place.record_data_entries({ name: 'Harbor Hall' }, cadastre) },
          forge: -> { place.forge },
          forge!: -> { place.forge! },
          forge_diff: -> { place.forge_diff },
          member_sources: -> { place.member_sources(association, id: 1) },
          tombstones: -> { place.tombstones(association) },
          unlisted_members: -> { place.unlisted_members(association) },
          source_values: -> { model.source_values(association, records: [place]) }
        }
        operations.each do |operation, call|
          expect(&call).to raise_error(ArgumentError, message), "#{name} #{operation}"
        end
        expect { LaForge.verify_declarations!(model) }.to raise_error(LaForge::DeclarationError, message)
      end

    end

    it "raises LaForge's message for an owner with a composite primary key where an operation reads its tracked associations first" do
      composite = stub_const('CompositeKeyedPlace', Class.new(ActiveRecord::Base))
      composite.table_name = 'places'
      composite.primary_key = %i[name number]
      composite.has_many :tenants, as: :occupiable
      composite.laforged associations: { tenants: { key: :external_id } }

      # Such an owner can't be laforged at all, and `forge` raises Rails' error on its entries before reading its tracked associations
      expect { composite.source_values(:tenants, records: []) }.to raise_error(ArgumentError, /CompositeKeyedPlace#tenants links its members by a composite key/)
      expect { LaForge.verify_declarations!(composite) }.to raise_error(LaForge::DeclarationError, /CompositeKeyedPlace#tenants links its members by a composite key/)
    end

    it "resolves a subclass's tracked associations, declared on it apart from its parent's" do
      parent = declare_place('ParentPlace', associations: { place_categories: {} })
      shop = stub_const('ShopPlace', Class.new(parent))
      shop.laforged associations: { ordered_place_categories: { order_column: :rank } }

      expect(parent.laforge.associations.keys).to eq(%w[place_categories])
      expect { shop.laforge.associations }.to raise_error(ArgumentError, /ShopPlace#ordered_place_categories order_column: "rank" is not a column/)
    end

    it 'passes for valid declarations' do
      expect { LaForge.verify_declarations!(declare_place('ValidPlace', **every_kind), Place, Tenant) }.not_to raise_error
    end

    it 'raises for each check that needs the database, as its first use would' do
      expect { LaForge.verify_declarations!(declare_place('OrderedPlace', associations: { ordered_place_categories: { order_column: :rank } })) }
        .to raise_error(LaForge::DeclarationError, /OrderedPlace#ordered_place_categories order_column: "rank" is not a column of place_categories/)
      expect { LaForge.verify_declarations!(declare_place('KeyedPlace', associations: { keyed_tenants: { key: :registration_number, tombstone_matcher: ->(*) {} } })) }
        .to raise_error(LaForge::DeclarationError, /KeyedPlace#keyed_tenants does not use a tombstone_matcher: its members are keyed by registration_number/)
      expect { LaForge.verify_declarations!(declare_place('MatchedPlace', match_by: { nickname: ->(value) { value } })) }
        .to raise_error(LaForge::DeclarationError, /MatchedPlace has no attribute nickname to match/)

      composite = stub_const('CompositeKeyedPlace', Class.new(ActiveRecord::Base))
      composite.table_name = 'places'
      composite.primary_key = %i[name number]
      composite.has_many :tenants, as: :occupiable
      composite.laforged associations: { tenants: { key: :external_id } }
      expect { LaForge.verify_declarations!(composite) }
        .to raise_error(LaForge::DeclarationError, /CompositeKeyedPlace#tenants links its members by a composite key \(CompositeKeyedPlace's composite primary key\)/)
    end

    it "raises for a skip_record_levels method name the model defines no public method taking the attribute's name for, as its first ranking would" do
      missing = declare_place('SkippingPlace', skip_record_levels: :follows_model_order?)
      expect { LaForge.verify_declarations!(missing) }
        .to raise_error(LaForge::DeclarationError, /SkippingPlace's laforged skip_record_levels: names :follows_model_order\?, which is not a public method SkippingPlace defines/)

      missing.define_method(:follows_model_order?) { true }
      expect { LaForge.verify_declarations!(missing) }.to raise_error(LaForge::DeclarationError, /SkippingPlace#follows_model_order\? does not take one argument/)

      missing.define_method(:follows_model_order?) { |attribute_name| attribute_name == 'name' }
      expect { LaForge.verify_declarations!(missing) }.not_to raise_error
    end

    it 'checks LaForge.skip_record_levels against each model it applies to, a member model included, and every loaded model when given none' do
      LaForge.skip_record_levels = :follows_model_order?
      skipping = declare_place('SkippingPlace', associations: { tenants: {} })
      skipping.define_method(:follows_model_order?) { |attribute_name| attribute_name == 'name' }
      missing = /LaForge.skip_record_levels names :follows_model_order\?, which is not a public method Tenant defines/

      expect { LaForge.verify_declarations!(skipping) }.not_to raise_error
      expect { LaForge.verify_declarations!(skipping, Tenant) }.to raise_error(LaForge::DeclarationError, missing)
      expect { LaForge.verify_declarations! }.to raise_error(LaForge::DeclarationError) { |error|
        messages = error.errors.map(&:message)
        expect(messages).to include(missing)
        expect(messages.grep(/SkippingPlace/)).to be_empty
      }
    ensure
      LaForge.skip_record_levels = nil
    end

    it 'raises once for several failures, listing each' do
      model = declare_place('FaultyPlace', associations: { ordered_place_categories: { order_column: :name }, keyed_tenants: { key: :unit, tombstone_matcher: ->(*) {} } },
                                           match_by: { nickname: ->(value) { value } })

      expect { LaForge.verify_declarations!(model) }.to raise_error(LaForge::DeclarationError) { |error|
        expect(error.errors.map(&:message)).to contain_exactly(/order_column: "name" is not a column/, /keyed_tenants does not use a tombstone_matcher/, /has no attribute nickname/)
        expect(error.message).to start_with("3 laforged declarations are invalid:\n- FaultyPlace")
      }
    end

    it 'reports every match_by attribute the model does not have' do
      model = declare_place('MatchedPlace', match_by: { nickname: ->(value) { value }, motto: ->(value) { value } })

      expect { LaForge.verify_declarations!(model) }.to raise_error(LaForge::DeclarationError) { |error|
        expect(error.errors.map(&:message)).to eq(['MatchedPlace has no attribute nickname to match. Name a column or an attribute with a setter',
                                                   'MatchedPlace has no attribute motto to match. Name a column or an attribute with a setter'])
      }
    end

    it 'raises for an argument that is not a laforged model' do
      stub_const('PlainPlace', Class.new(ActiveRecord::Base) { self.table_name = 'places' })

      expect { LaForge.verify_declarations!(PlainPlace) }.to raise_error(ArgumentError, /takes laforged models, not PlainPlace. Declare `laforged` on the model/)
      expect { LaForge.verify_declarations!('Place') }.to raise_error(ArgumentError, /takes laforged models, not "Place"/)
    end

    it 'checks every laforged model that is loaded when given none' do
      declare_place('FaultyPlace', match_by: { nickname: ->(value) { value } })

      expect { LaForge.verify_declarations! }.to raise_error(LaForge::DeclarationError, /FaultyPlace has no attribute nickname to match/)
    end

    it 'changes nothing' do
      model = declare_place('ValidPlace', **every_kind)
      writes = []
      ActiveSupport::Notifications.subscribed(->(*, payload) { writes << payload[:sql] if payload[:sql].match?(/\A\s*(INSERT|UPDATE|DELETE|CREATE|ALTER|DROP)/i) }, 'sql.active_record') do
        LaForge.verify_declarations!(model)
      end

      expect(writes).to be_empty
      expect(model.laforge.association(:place_categories).key).to eq(['category_id'])
    end
  end
end

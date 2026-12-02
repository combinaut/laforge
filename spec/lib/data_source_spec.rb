require 'spec_helper'

describe LaForge::DataSource do
  describe '::normalize_source_id' do
    let!(:data_source) { described_class.find_or_create_by!(key: "channel_2") { |source| source.precedence = 7 } }

    it 'resolves a key containing a digit by key' do
      expect(described_class.normalize_source_id("channel_2")).to eq(data_source.id)
    end

    it 'resolves an all-digit string as an id' do
      expect(described_class.normalize_source_id(data_source.id.to_s)).to eq(data_source.id)
    end

    it 'resolves an integer as an id' do
      expect(described_class.normalize_source_id(data_source.id)).to eq(data_source.id)
    end

    it 'resolves a DataSource to its id' do
      expect(described_class.normalize_source_id(data_source)).to eq(data_source.id)
    end

    it 'raises for a key with no matching source, naming the key' do
      expect { described_class.normalize_source_id("channel_3") }
        .to raise_exception(described_class::Invalid, /Could not find a DataSource with the key "channel_3"\. Create it with LaForge::DataSource\.create!\(key: "channel_3"/)
    end

    it 'resolves a Symbol as its String' do
      expect(described_class.normalize_source_id(:channel_2)).to eq(data_source.id)
      expect(described_class.normalize_source_id(data_source.id.to_s.to_sym)).to eq(data_source.id)
      expect { described_class.normalize_source_id(:channel_3) }.to raise_exception(described_class::Invalid, /the key "channel_3"/)
    end

    it "looks a key up as the column's collation compares it, ignoring case on MySQL's default" do
      expect(described_class.normalize_source_id('CHANNEL_2')).to eq(data_source.id)
      expect(described_class.normalize_source_id(:Channel_2)).to eq(data_source.id)
    end

    it 'raises for a value that is not a source, its id or its key' do
      expect { described_class.normalize_source_id(1.5) }.to raise_exception(described_class::Invalid, /Could not find a DataSource from 1\.5, a Float\. Pass a DataSource, its id, or its key/)
    end
  end

  describe '::find_by_key' do
    it 'raises what the database raised when the table has the key column' do
      allow(described_class).to receive(:find_by).and_raise(ActiveRecord::StatementInvalid, 'Lost connection to server')

      expect { described_class.find_by_key('cadastre') }.to raise_exception(ActiveRecord::StatementInvalid, 'Lost connection to server')
    end
  end

  it 'rejects an all-digit key, which LaForge reads as a source id' do
    source = described_class.new(key: '2024', precedence: 7)

    expect(source).not_to be_valid
    expect(source.errors.full_messages_for(:key)).to eq(['Key is all digits, which LaForge reads as a source id; add a letter'])
    expect(described_class.new(key: 'route_66', precedence: 7).tap(&:valid?).errors[:key]).to be_empty
  end

  it 'has a unique index on key, for a source saved without validation' do
    described_class.find_or_create_by!(key: 'cadastre') { |source| source.precedence = 7 }

    expect { described_class.new(key: 'Cadastre').save!(validate: false) }.to raise_exception(ActiveRecord::RecordNotUnique)
  ensure
    described_class.where(key: 'cadastre').delete_all
  end

  describe 'without the key column' do
    self.use_transactional_tests = false # MySQL commits a schema change at once

    let(:connection) { ActiveRecord::Base.connection }

    around do |example|
      connection.rename_column(:laforge_data_sources, :key, :name)
      described_class.reset_column_information
      example.run
    ensure
      connection.rename_column(:laforge_data_sources, :name, :key)
      described_class.reset_column_information
    end

    it 'raises on a lookup by key, naming the generator that renames name to key' do
      expect { described_class.normalize_source_id('cadastre') }
        .to raise_exception(ActiveRecord::MigrationError, /laforge_data_sources has no key column\. Run `rails generate laforge:source_key` and `rails db:migrate`, which rename its name column to key/)
    end
  end
end

require 'spec_helper'

# The application destroys a member that sources list, outside a forge. The business directory and the cadastre list
# a tenant's opening hours, keyed by day, and a place's tenants, keyed by id. The map editor has the highest precedence.
describe 'Forgetting a destroyed member' do
  include ActiveSupport::Testing::TimeHelpers

  let!(:cadastre) { LaForge::DataSource.create!(key: 'cadastre', precedence: 21) }
  let!(:business_directory) { LaForge::DataSource.create!(key: 'business_directory', precedence: 22) }
  let!(:map_editor) { LaForge::DataSource.create!(key: 'map_editor', precedence: 23) }

  def member_list(record, name, source) = LaForge::DataEntry.find_by(record: record, attribute_name: name, source_id: source.id)&.value

  describe 'a member named by key columns' do
    let(:tenant) { Tenant.create!(name: 'Corner Café') }

    before do
      tenant.forge! do
        tenant.record_data_entries({ opening_hours: [{ day: 1, opens_at: '08:00' }, { day: 2, opens_at: '09:00' }] }, business_directory)
        tenant.record_data_entries({ opening_hours: { include: [{ day: 1, opens_at: '07:30' }] } }, cadastre, mode: :partial)
      end
      tenant.reload
    end

    def monday = tenant.opening_hours.find_by(day: 1)

    it 'is no longer named by any member list, so the next forge does not build it again' do
      monday.destroy!
      expect(member_list(tenant, 'opening_hours', business_directory)).to eq([{ 'day' => 2 }])
      expect(LaForge::MemberList.new(member_list(tenant, 'opening_hours', cadastre))).to be_vacant # left with nothing, for the next forge to destroy
      tenant.reload.forge!
      expect(tenant.reload.opening_hours.map(&:day)).to eq([2])
    end

    it 'leaves the member lists as the forge left them when the forge removes the member' do
      tenant.forge! { tenant.record_data_entries({ opening_hours: { exclude: [{ day: 1 }] } }, map_editor, mode: :partial) }
      expect(tenant.reload.opening_hours.map(&:day)).to eq([2])
      expect(member_list(tenant, 'opening_hours', cadastre)['include']).to eq([{ 'day' => 1 }])
    end

    it "drops what the member lists held pending for it, so it doesn't reach a member built later with its key" do
      tenant.record_data_entries({ opening_hours: { include: [{ day: 1, opens_at: '06:00' }] } }, map_editor, mode: :partial)
      tenant.save!
      monday.destroy!
      expect(LaForge::MemberList.new(member_list(tenant, 'opening_hours', map_editor))).to be_vacant
      tenant.reload.forge! { tenant.record_data_entries({ opening_hours: { include: [{ day: 1 }] } }, map_editor, mode: :partial) } # the directory's complete list excludes it
      expect(monday.opens_at).to be_nil
    end

    it 'keeps an exclusion, so a lower precedence source does not add the member back' do
      tenant.record_data_entries({ opening_hours: { exclude: [{ day: 1 }] } }, map_editor, mode: :edit)
      tenant.save! # not forged, so the member is still there
      monday.destroy!
      expect(member_list(tenant, 'opening_hours', map_editor)).to include('exclude' => [{ 'day' => 1 }])
      tenant.reload.forge!
      expect(tenant.reload.opening_hours.map(&:day)).to eq([2])
    end

    it 'forgets an exclusion with tombstone: false, which keeps nothing once its member is gone' do
      sunday = tenant.opening_hours.create!(day: 7, opens_at: '10:00') # no source lists it
      tenant.reload.record_data_entries({ opening_hours: { exclude: [{ day: 7 }], tombstone: false } }, map_editor, mode: :edit)
      tenant.save!
      sunday.destroy!
      expect(LaForge::MemberList.new(member_list(tenant, 'opening_hours', map_editor))).to be_vacant
    end

    it 'leaves the member lists as they were when the destroy is rolled back' do
      before = [member_list(tenant, 'opening_hours', business_directory), member_list(tenant, 'opening_hours', cadastre)]
      OpeningHour.transaction do
        monday.destroy!
        raise ActiveRecord::Rollback
      end
      expect([member_list(tenant, 'opening_hours', business_directory), member_list(tenant, 'opening_hours', cadastre)]).to eq(before)
    end

    it 'keeps the recorded_at of each member list it changes' do
      recorded_at = LaForge::DataEntry.find_by(record: tenant, attribute_name: 'opening_hours', source_id: business_directory.id).recorded_at
      monday.destroy!
      expect(LaForge::DataEntry.find_by(record: tenant, attribute_name: 'opening_hours', source_id: business_directory.id).recorded_at).to eq(recorded_at)
    end
  end

  describe 'a member named by its id' do
    let(:place) { Place.create!(name: 'Harbor Building') }
    let!(:cafe) do
      place.forge! { place.record_data_entries({ tenants: [{ new: 'cafe', name: 'Corner Café' }, { new: 'books', name: 'Harbor Books' }] }, business_directory, mode: :edit) }
      place.tenants.find_by!(name: 'Corner Café')
    end
    let!(:books) { place.tenants.find_by!(name: 'Harbor Books') }

    before { place.reload }

    it 'is no longer named by any member list, so the forge neither skips it nor warns' do
      place.forge! { place.record_data_entries({ tenants: [{ id: cafe.id }, { id: books.id }] }, cadastre) }
      Tenant.find(cafe.id).destroy!
      expect(member_list(place, 'tenants', cadastre)).to eq([{ 'id' => books.id }])
      expect(member_list(place, 'tenants', business_directory)['include']).to eq([{ 'id' => books.id }])
      expect(place.reload.forge_diff['tenants']).not_to have_key(:skipped)
      expect(place.member_sources(:tenants, id: cafe.id)[:listed_by]).to be_empty
    end

    it 'gets a tombstone when a partial list excludes it, so a source listing it again is still recognized' do
      place.record_data_entries({ tenants: { exclude: [{ id: cafe.id }] } }, map_editor, mode: :edit)
      place.save! # not forged, so the tenant is still there
      Tenant.find(cafe.id).destroy!
      expect(place.reload.tombstones(:tenants).map { |tombstone| tombstone.attributes['name'] }).to eq(['Corner Café'])
      place.forge! { place.record_data_entries({ tenants: [{ new: 'again', name: 'Corner Café' }] }, cadastre, mode: :edit) }
      expect(place.reload.tenants.map(&:name)).to eq(['Harbor Books'])
    end

    it 'gets no tombstone when only an expired partial list or an inactive source excludes it' do
      place.record_data_entries({ tenants: { exclude: [{ id: cafe.id }] } }, map_editor, mode: :edit)
      place.record_data_entries({ tenants: { exclude: [{ id: cafe.id }] } }, cadastre, mode: :edit, expires_at: Time.current)
      place.save!
      map_editor.update!(active: false)
      Tenant.find(cafe.id).destroy!
      expect(LaForge::DataEntry.where(record: place, attribute_name: 'tenants').map { |entry| entry.value['tombstones'] }).to all(be_blank)
    end

    it 'changes and saves the loaded member lists of an owner it was destroyed through' do
      place.data_entries.load
      place.tenants.destroy(cafe)
      expect(place.data_entries.find { |entry| entry.attribute_name == 'tenants' }).not_to be_changed
      expect(member_list(place, 'tenants', business_directory)['include']).to eq([{ 'id' => books.id }])
      place.forge!
      expect(place.reload.tenants).to eq([books])
    end

    it "writes the change with the owner's save when the member list has unsaved changes of its own" do
      place.record_data_entries({ tenants: { include: [{ id: books.id, unit: '2B' }] } }, business_directory, mode: :edit)
      place.tenants.destroy(cafe)
      expect(member_list(place, 'tenants', business_directory)['include']).to contain_exactly({ 'id' => cafe.id }, { 'id' => books.id })
      place.forge!
      expect(member_list(place, 'tenants', business_directory)['include']).to eq([{ 'id' => books.id }])
      expect(books.reload.unit).to eq('2B')
    end

    it 'leaves the member lists as the forge left them when the forge removes the member' do
      place.forge! { place.record_data_entries({ tenants: { exclude: [{ id: cafe.id }] } }, map_editor, mode: :edit) }
      expect(Tenant.exists?(cafe.id)).to be(false)
      expect(place.reload.tombstones(:tenants).map { |tombstone| tombstone.attributes['name'] }).to eq(['Corner Café'])
      expect(member_list(place, 'tenants', business_directory)['include']).to contain_exactly({ 'id' => books.id }, hash_including('tombstone'))
    end

    it "destroys members with their owner without changing the owner's member lists, which go with it" do
      updates = []
      counter = ->(*, payload) { updates << payload[:sql] if payload[:sql].start_with?('UPDATE') && payload[:sql].include?('laforge_data_entries') }
      ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { place.destroy! }
      expect(Tenant.where(id: [cafe.id, books.id])).to be_empty
      expect(updates).to be_empty
    end

    it 'reads no member list when the destroyed record is not a member of a tracked association' do
      unowned = Tenant.create!(name: 'Kiosk')
      statements = []
      counter = ->(*, payload) { statements << payload[:sql] if payload[:sql].include?('laforge_data_entries') && payload[:sql].start_with?('SELECT') }
      ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { unowned.destroy! }
      expect(statements).to be_empty
    end
  end

  describe 'loading, destroys through the owner, and scopes' do
    def statements_on(table)
      statements = []
      counter = ->(*, payload) { statements << payload[:sql] if payload[:sql].include?(table) }
      ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { yield }
      statements
    end

    def entry_value(record_type, record_id, name, source) = LaForge::DataEntry.find_by(record_type: record_type, record_id: record_id, attribute_name: name, source_id: source.id)&.value

    it 'forgets a member whose owner model has not loaded yet' do
      expect(Object.autoload?(:LazyKiosk)).to be_truthy
      kiosk = Kiosk.create!(name: 'Quay Kiosk')
      hour = LazyHour.create!(kiosk_id: kiosk.id, day: 1)
      LaForge::DataEntry.create!(record_type: 'LazyKiosk', record_id: kiosk.id, attribute_name: 'lazy_hours', source_id: business_directory.id,
                                 value: [{ 'day' => 1 }, { 'day' => 2 }], recorded_at: Time.current)
      hour.destroy!
      expect(entry_value('LazyKiosk', kiosk.id, 'lazy_hours', business_directory)).to eq([{ 'day' => 2 }])
    end

    context 'with a tenant and its opening hours' do
      let(:tenant) { Tenant.create!(name: 'Corner Café') }

      before do
        tenant.forge! { tenant.record_data_entries({ opening_hours: [{ day: 1, opens_at: '08:00' }, { day: 2, opens_at: '09:00' }] }, business_directory) }
        tenant.reload
      end

      it 'forgets a member the application marked for destruction and saved through its owner' do
        tenant.opening_hours.find { |hour| hour.day == 1 }.mark_for_destruction
        tenant.save!
        expect(member_list(tenant, 'opening_hours', business_directory)).to eq([{ 'day' => 2 }])
      end

      it 'forgets a member destroyed through nested attributes' do
        stub_const('EditableTenant', Class.new(Tenant)) # nested attributes without changing Tenant for later examples
        EditableTenant.accepts_nested_attributes_for :opening_hours, allow_destroy: true
        monday = tenant.opening_hours.find_by(day: 1)
        EditableTenant.find(tenant.id).update!(opening_hours_attributes: [{ id: monday.id, _destroy: true }])
        expect(member_list(tenant, 'opening_hours', business_directory)).to eq([{ 'day' => 2 }])
      end

      it 'forgets it in an expired member list and an inactive source\'s too' do
        tenant.forge! { tenant.record_data_entries({ opening_hours: { include: [{ day: 1 }] } }, cadastre, mode: :partial, expires_at: Time.current) }
        tenant.forge! { tenant.record_data_entries({ opening_hours: { include: [{ day: 1 }, { day: 2 }] } }, map_editor, mode: :partial) }
        map_editor.update!(active: false)
        tenant.opening_hours.find_by(day: 1).destroy!
        expect(LaForge::MemberList.new(member_list(tenant, 'opening_hours', cadastre))).to be_vacant
        expect(member_list(tenant, 'opening_hours', map_editor)['include']).to eq([{ 'day' => 2 }])
      end

      it 'keeps the expiry of an exclusion it keeps, and drops that of an inclusion' do
        travel_to(1.minute.from_now) do
          tenant.record_data_entries({ opening_hours: { exclude: [{ day: 1 }] } }, map_editor, mode: :edit, expires_at: 1.day.from_now)
          tenant.record_data_entries({ opening_hours: { include: [{ day: 2 }] } }, cadastre, mode: :edit, expires_at: 1.day.from_now)
          tenant.save!
        end
        tenant.opening_hours.find_by(day: 1).destroy!
        tenant.opening_hours.find_by(day: 2).destroy!
        expect(member_list(tenant, 'opening_hours', map_editor)['expiries'].map { |item| item['key'] }).to eq([{ 'day' => 1 }])
        expect(LaForge::MemberList.new(member_list(tenant, 'opening_hours', cadastre))).to be_vacant
        expect(member_list(tenant, 'opening_hours', cadastre)['expiries']).to be_blank
      end

      it 'forgets that a member list withdrew the member' do
        tenant.record_data_entries({ opening_hours: [{ day: 2 }] }, business_directory) # withdraws day 1 until a forge acts on it
        tenant.save!
        expect(member_list(tenant, 'opening_hours', business_directory)['withdrawn']).to eq([{ 'day' => 1 }])
        tenant.opening_hours.find_by(day: 1).destroy!
        expect(member_list(tenant, 'opening_hours', business_directory)).to eq([{ 'day' => 2 }])
      end
    end

    context 'with a kiosk' do
      let(:kiosk) { Kiosk.create!(name: 'Quay Kiosk') }

      it 'leaves alone the member lists of another association on the same foreign key whose scope the member is outside' do
        kiosk.forge! { kiosk.record_data_entries({ regular_hours: [{ day: 1, opens_at: '08:00' }], holiday_hours: [{ day: 1, opens_at: '10:00' }] }, business_directory) }
        KioskHour.find_by!(kiosk_id: kiosk.id, kind: 'regular').destroy!
        expect(member_list(kiosk, 'holiday_hours', business_directory)).to eq([{ 'day' => 1 }])
        expect(member_list(kiosk, 'regular_hours', business_directory)).to eq([])
        kiosk.reload.forge!
        expect(KioskHour.where(kiosk_id: kiosk.id).pluck(:kind)).to eq(['holiday'])
      end

      it 'forgets a has_one member replaced by assignment' do
        kiosk.forge! { kiosk.record_data_entries({ sign: { code: 'A', text: 'Open' } }, business_directory) }
        kiosk.reload.sign = KioskSign.new(code: 'B')
        expect(KioskSign.where(code: 'A')).to be_empty
        expect(member_list(kiosk, 'sign', business_directory)).to eq([])
      end

      it 'leaves the member list as the forge left it when the forge replaces a has_one member' do
        kiosk.forge! { kiosk.record_data_entries({ sign: { code: 'A', text: 'Open' } }, business_directory) }
        kiosk.reload.forge! { kiosk.record_data_entries({ sign: { code: 'B', text: 'Closed' } }, business_directory) }
        expect(KioskSign.where(kiosk_id: kiosk.id).pluck(:code)).to eq(['B'])
        expect(member_list(kiosk, 'sign', business_directory)).to eq([{ 'code' => 'B' }])
      end

      it 'writes nothing to the member lists of an owner destroyed through another association' do
        kiosk.forge! { kiosk.record_data_entries({ regular_hours: [{ day: 1 }, { day: 2 }] }, business_directory) }
        updates = statements_on('laforge_data_entries') { kiosk.reload.destroy! }.grep(/\AUPDATE/)
        expect(KioskHour.where(kiosk_id: kiosk.id)).to be_empty
        expect(updates).to be_empty
      end

      it "forgets a member only in the member lists of the association whose `primary_key:` its belongs_to points at" do
        other = Kiosk.create!(name: 'Harbor Kiosk')
        kiosk.update!(number: other.id) # kiosk's numbered hours are those whose kiosk_id is other's id
        hour = KioskHour.create!(kiosk_id: other.id, kind: 'numbered', day: 1)
        kiosk.forge! { kiosk.record_data_entries({ numbered_hours: { include: [{ day: 1 }] } }, business_directory, mode: :partial) }
        other.forge! { other.record_data_entries({ regular_hours: { include: [{ day: 1 }] } }, business_directory, mode: :partial) }
        hour.destroy!
        expect(member_list(kiosk, 'numbered_hours', business_directory)['include']).to eq([])
        expect(member_list(other, 'regular_hours', business_directory)['include']).to eq([{ 'day' => 1 }])
      end

      it 'leaves alone the member lists of an owner the member was moved to without saving' do
        other = Kiosk.create!(name: 'Harbor Kiosk')
        kiosk.forge! { kiosk.record_data_entries({ sign: { code: 'A', text: 'Open' } }, business_directory) }
        other.forge! { other.record_data_entries({ sign: { code: 'A', text: 'Closed' } }, business_directory) }
        sign = KioskSign.find_by!(kiosk_id: kiosk.id)
        sign.kiosk_id = other.id # not saved, so the row is still kiosk's
        sign.destroy!
        expect(member_list(other, 'sign', business_directory)).to eq([{ 'code' => 'A' }])
        expect(other.reload.unlisted_members(:sign)).to be_empty
      end

      it 'reads only the association\'s entries, and no precedence rules' do
        kiosk.forge! { kiosk.record_data_entries({ name: 'Quay Kiosk', regular_hours: [{ day: 1 }, { day: 2 }] }, business_directory) }
        hour = KioskHour.find_by!(kiosk_id: kiosk.id, day: 1)
        statements = statements_on('laforge_') { hour.destroy! }
        expect(statements.grep(/\ASELECT.*laforge_precedence_rules/)).to be_empty # deleting the member's own precedence rules reads none
        expect(statements.grep(/\ASELECT.*laforge_data_entries/)).to all(include('attribute_name'))
      end
    end

    it 'forgets a member in an association whose scope finds rows by a nil column' do
      stub_const('UnsetHour', Class.new(ActiveRecord::Base))
      UnsetHour.table_name = 'kiosk_hours'
      UnsetHour.belongs_to :kiosk, class_name: 'UnsetKiosk'
      stub_const('UnsetKiosk', Class.new(ActiveRecord::Base))
      UnsetKiosk.table_name = 'kiosks'
      UnsetKiosk.has_many :unset_hours, -> { where(opens_at: nil) }, class_name: 'UnsetHour', foreign_key: :kiosk_id
      UnsetKiosk.laforged(associations: { unset_hours: { key: :day } })
      kiosk = UnsetKiosk.create!(name: 'Quay Kiosk')
      kiosk.forge! { kiosk.record_data_entries({ unset_hours: [{ day: 1 }, { day: 2 }] }, business_directory) }
      UnsetHour.find_by!(kiosk_id: kiosk.id, day: 1).destroy!
      expect(member_list(kiosk, 'unset_hours', business_directory)).to eq([{ 'day' => 2 }])
    end

    it 'leaves alone the member lists of an association whose `where.not` scope leaves the member out' do
      stub_const('SplitHour', Class.new(ActiveRecord::Base))
      SplitHour.table_name = 'kiosk_hours'
      SplitHour.belongs_to :kiosk, class_name: 'SplitKiosk'
      stub_const('SplitKiosk', Class.new(ActiveRecord::Base))
      SplitKiosk.table_name = 'kiosks'
      SplitKiosk.has_many :holiday_hours, -> { where(kind: 'holiday') }, class_name: 'SplitHour', foreign_key: :kiosk_id
      SplitKiosk.has_many :other_hours, -> { where.not(kind: 'holiday') }, class_name: 'SplitHour', foreign_key: :kiosk_id
      SplitKiosk.laforged(associations: { holiday_hours: { key: :day }, other_hours: { key: :day } })
      kiosk = SplitKiosk.create!(name: 'Quay Kiosk')
      kiosk.forge! { kiosk.record_data_entries({ holiday_hours: [{ day: 1 }], other_hours: [{ day: 1 }, { day: 2 }] }, business_directory) }
      SplitHour.find_by!(kiosk_id: kiosk.id, kind: 'holiday').destroy!
      expect(member_list(kiosk, 'holiday_hours', business_directory)).to eq([])
      expect(member_list(kiosk, 'other_hours', business_directory)).to eq([{ 'day' => 1 }, { 'day' => 2 }])
      expect(kiosk.unlisted_members(:other_hours)).to be_empty
    end

    it 'forgets a member of an owner whose model tracks it only on a subclass' do
      stub_const('BaseKiosk', Class.new(ActiveRecord::Base))
      BaseKiosk.table_name = 'kiosks'
      BaseKiosk.inheritance_column = :name # the kiosks table has no type column
      stub_const('BaseKioskHour', Class.new(ActiveRecord::Base))
      BaseKioskHour.table_name = 'kiosk_hours'
      BaseKioskHour.belongs_to :kiosk, class_name: 'BaseKiosk'
      stub_const('CornerKiosk', Class.new(BaseKiosk))
      CornerKiosk.has_many :hours, class_name: 'BaseKioskHour', foreign_key: :kiosk_id
      CornerKiosk.laforged(associations: { hours: { key: :day } })
      kiosk = CornerKiosk.create!
      kiosk.forge! { kiosk.record_data_entries({ hours: [{ day: 1 }, { day: 2 }] }, business_directory) }
      BaseKioskHour.find_by!(kiosk_id: kiosk.id, day: 1).destroy!
      expect(member_list(kiosk, 'hours', business_directory)).to eq([{ 'day' => 2 }])
    end

    it 'loads no owner whose model tracks nothing on that foreign key' do
      stub_const('KioskNote', Class.new(ActiveRecord::Base))
      KioskNote.table_name = 'kiosk_hours'
      KioskNote.belongs_to :kiosk
      KioskNote.laforged
      note = KioskNote.create!(kiosk: Kiosk.create!(name: 'Quay Kiosk'), day: 1)
      selects = []
      counter = ->(*, payload) { selects << payload[:sql] if payload[:sql].start_with?('SELECT') && payload[:sql].include?('`kiosks`') }
      ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { KioskNote.find(note.id).destroy! }
      expect(selects).to be_empty
    end

    it "raises, naming the belongs_to to add, when the member's model declares none on the owner's foreign key" do
      stub_const('LooseHour', Class.new(ActiveRecord::Base))
      LooseHour.table_name = 'kiosk_hours'
      stub_const('LooseKiosk', Class.new(ActiveRecord::Base))
      LooseKiosk.table_name = 'kiosks'
      LooseKiosk.has_many :hours, class_name: 'LooseHour', foreign_key: :kiosk_id
      LooseKiosk.laforged(associations: { hours: { key: :day } })
      message = "LooseKiosk#hours has LooseHour members, which declare no belongs_to on kiosk_id, so destroying one can't find its owner. " \
                "Add `belongs_to :loose_kiosk, foreign_key: :kiosk_id` to LooseHour"
      expect { LooseKiosk.laforge.associations }.to raise_error(ArgumentError, message)
    end

    it "raises, naming the belongs_to to add, when the member's belongs_to on the owner's foreign key points at another column than the association's `primary_key:`" do
      stub_const('LooseHour', Class.new(ActiveRecord::Base))
      LooseHour.table_name = 'kiosk_hours'
      LooseHour.belongs_to :loose_kiosk, foreign_key: :kiosk_id # by id
      stub_const('LooseKiosk', Class.new(ActiveRecord::Base))
      LooseKiosk.table_name = 'kiosks'
      LooseKiosk.has_many :numbered_hours, class_name: 'LooseHour', foreign_key: :kiosk_id, primary_key: :number
      LooseKiosk.laforged(associations: { numbered_hours: { key: :day } })
      message = "LooseKiosk#numbered_hours has LooseHour members, which declare no belongs_to on kiosk_id with primary_key: :number, so destroying one can't find its owner. " \
                "Add `belongs_to :loose_kiosk_by_number, class_name: 'LooseKiosk', foreign_key: :kiosk_id, primary_key: :number` to LooseHour"
      expect { LooseKiosk.laforge.associations }.to raise_error(ArgumentError, message)
    end

    it 'forgets a member whose foreign key column is a string' do
      stub_const('TextKeyHour', Class.new(ActiveRecord::Base))
      TextKeyHour.table_name = 'kiosk_hours'
      TextKeyHour.belongs_to :kiosk, class_name: 'TextKeyKiosk', foreign_key: :opens_at # a string column
      stub_const('TextKeyKiosk', Class.new(ActiveRecord::Base))
      TextKeyKiosk.table_name = 'kiosks'
      TextKeyKiosk.has_many :hours, class_name: 'TextKeyHour', foreign_key: :opens_at
      TextKeyKiosk.laforged(associations: { hours: { key: :day } })
      kiosk = TextKeyKiosk.create!(name: 'Quay Kiosk')
      kiosk.forge! { kiosk.record_data_entries({ hours: [{ day: 1 }, { day: 2 }] }, business_directory) }
      TextKeyHour.find_by!(opens_at: kiosk.id.to_s, day: 1).destroy!
      expect(member_list(kiosk, 'hours', business_directory)).to eq([{ 'day' => 2 }])
    end

    it 'leaves the member lists alone when a callback aborts the destroy inside a transaction' do
      stub_const('KeptHour', Class.new(ActiveRecord::Base))
      KeptHour.table_name = 'kiosk_hours'
      KeptHour.belongs_to :kiosk, class_name: 'KeptKiosk'
      KeptHour.before_destroy { throw :abort }
      stub_const('KeptKiosk', Class.new(ActiveRecord::Base))
      KeptKiosk.table_name = 'kiosks'
      KeptKiosk.has_many :hours, class_name: 'KeptHour', foreign_key: :kiosk_id
      KeptKiosk.laforged(associations: { hours: { key: :day } })
      kiosk = KeptKiosk.create!(name: 'Quay Kiosk')
      kiosk.forge! { kiosk.record_data_entries({ hours: [{ day: 1 }, { day: 2 }] }, business_directory) }
      hour = kiosk.hours.find_by!(day: 1)
      KeptKiosk.transaction { expect(hour.destroy).to be(false) } # the destroy's own rollback joins this transaction, so undoes nothing
      expect(member_list(kiosk, 'hours', business_directory)).to eq([{ 'day' => 1 }, { 'day' => 2 }])
    end

    it 'forgets the member only in the member lists of the owner its polymorphic belongs_to names' do
      stub_const('Stall', Class.new(ActiveRecord::Base))
      Stall.table_name = 'kiosks'
      Stall.has_many :tenants, as: :occupiable, dependent: :destroy
      Stall.laforged(associations: { tenants: { key: :external_id } })
      place = Place.create!(name: 'Harbor Building')
      stall = Stall.create!(id: place.id, name: 'Quay Stall') # the same id as the place
      place.forge! { place.record_data_entries({ tenants: [{ name: 'Corner Café' }] }, business_directory, mode: :partial) }
      stall.forge! { stall.record_data_entries({ tenants: [{ external_id: 'cafe', name: 'Corner Café' }] }, business_directory) }
      Tenant.find_by!(occupiable_type: 'Stall', external_id: 'cafe').destroy!
      expect(member_list(stall, 'tenants', business_directory)).to eq([])
      expect(member_list(place, 'tenants', business_directory)['include'].size).to eq(1)
    end

    it "forgets a member whose belongs_to points at the owner's `primary_key:` column" do
      stub_const('NumberedMarker', Class.new(ActiveRecord::Base))
      NumberedMarker.table_name = 'markers'
      NumberedMarker.belongs_to :markable, polymorphic: true, primary_key: :number
      stub_const('NumberedPlace', Class.new(ActiveRecord::Base))
      NumberedPlace.table_name = 'places'
      NumberedPlace.has_one :marker, as: :markable, primary_key: :number, class_name: 'NumberedMarker', dependent: :destroy
      NumberedPlace.laforged(associations: { marker: {} })
      numbered_place = NumberedPlace.create!(name: 'Harbor Building', number: 9_001)
      numbered_place.forge! { numbered_place.record_data_entries({ marker: { label: 'Harbor' } }, business_directory) }
      NumberedMarker.find_by!(markable_id: 9_001).destroy!
      expect(member_list(numbered_place, 'marker', business_directory)).to eq([])
    end

    it "updates only its owner's member list when the destroyed member is itself an owner" do
      place = Place.create!(name: 'Harbor Building')
      place.forge! { place.record_data_entries({ tenants: [{ new: 'cafe', name: 'Corner Café', opening_hours: [{ day: 1 }, { day: 2 }] }] }, business_directory, mode: :edit) }
      tenant = Tenant.find_by!(name: 'Corner Café')
      updates = statements_on('laforge_data_entries') { tenant.destroy! }.grep(/\AUPDATE/)
      expect(updates.size).to eq(1) # the place's member list, not the tenant's, which goes with it
      expect(OpeningHour.where(tenant_id: tenant.id)).to be_empty
    end

    context 'with a place and tenants named by id' do
      let(:place) { Place.create!(name: 'Harbor Building') }
      let!(:cafe) do
        place.forge! { place.record_data_entries({ tenants: [{ new: 'cafe', name: 'Corner Café' }, { new: 'books', name: 'Harbor Books' }] }, business_directory, mode: :edit) }
        place.tenants.find_by!(name: 'Corner Café')
      end
      let!(:books) { place.tenants.find_by!(name: 'Harbor Books') }

      before { place.reload }

      it 'gives no tombstone to an exclusion with tombstone: false, though the association has a tombstone_matcher' do
        kiosk_tenant = place.tenants.create!(name: 'Kiosk') # no source lists it
        place.reload.record_data_entries({ tenants: { exclude: [{ id: kiosk_tenant.id }], tombstone: false } }, map_editor, mode: :edit)
        place.save!
        Tenant.find(kiosk_tenant.id).destroy!
        expect(place.reload.tombstones(:tenants)).to be_empty
        expect(LaForge::MemberList.new(member_list(place, 'tenants', map_editor))).to be_vacant
      end

      it 'drops an inclusion and its pending items rather than naming them by the tombstone key' do
        place.record_data_entries({ tenants: { exclude: [{ id: cafe.id }] } }, cadastre, mode: :edit)
        place.record_data_entries({ tenants: { include: [{ id: cafe.id, unit: '9Z' }] } }, map_editor, mode: :edit)
        place.save!
        Tenant.find(cafe.id).destroy!
        expect(member_list(place, 'tenants', map_editor)).to be_nil.or(satisfy { |value| LaForge::MemberList.new(value).vacant? })
        place.reload.forge!
        expect(place.reload.tenants.map(&:name)).to eq(['Harbor Books'])
      end

      it 'leaves the loaded member lists of its owner as they were when the destroy is rolled back' do
        place.data_entries.load
        Tenant.transaction do
          place.tenants.destroy(cafe)
          raise ActiveRecord::Rollback
        end
        place.save!
        expect(member_list(place, 'tenants', business_directory)['include']).to contain_exactly({ 'id' => cafe.id }, { 'id' => books.id })
      end
    end
  end
end

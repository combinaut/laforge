# Schema and models for `forgetting_destroyed_members_spec.rb`: a kiosk whose opening hours are split between two
# tracked associations by a scope, with a keyed has_one, and an untracked association that destroys every hour.
# `LazyKiosk` and `LazyHour`, on the same tables, are left to `spec/autoload`, so a spec can destroy a member before
# its owner's model has loaded.
module ForgettingDestroyed
  def self.setup!
    ActiveRecord::Schema.define do
      create_table :kiosks, force: true do |t|
        t.string :name
        t.bigint :number # an owner key other than id
        t.timestamps null: false
      end

      create_table :kiosk_hours, force: true do |t|
        t.bigint :kiosk_id
        t.string :kind, null: false, default: 'regular'
        t.integer :day
        t.string :opens_at
      end

      create_table :kiosk_signs, force: true do |t|
        t.bigint :kiosk_id
        t.string :code
        t.string :text
      end
    end

    AssociationCapabilities.define(:KioskHour) do
      belongs_to :kiosk
      belongs_to :numbered_kiosk, class_name: 'Kiosk', foreign_key: :kiosk_id, primary_key: :number, optional: true # for numbered_hours
    end

    AssociationCapabilities.define(:KioskSign) do
      belongs_to :kiosk
    end

    AssociationCapabilities.define(:Kiosk) do
      has_many :all_hours, class_name: 'KioskHour', dependent: :destroy # untracked, destroys every hour with the kiosk
      has_many :regular_hours, -> { where(kind: 'regular') }, class_name: 'KioskHour'
      has_many :holiday_hours, -> { where(kind: 'holiday') }, class_name: 'KioskHour'
      has_many :numbered_hours, -> { where(kind: 'numbered') }, class_name: 'KioskHour', foreign_key: :kiosk_id, primary_key: :number # by its number
      has_one :sign, class_name: 'KioskSign', dependent: :destroy

      laforged associations: { regular_hours: { key: :day }, holiday_hours: { key: :day }, numbered_hours: { key: :day }, sign: { key: :code } }
    end

    Object.autoload(:LazyKiosk, File.expand_path('../autoload/lazy_kiosk.rb', __dir__))
    Object.autoload(:LazyHour, File.expand_path('../autoload/lazy_hour.rb', __dir__))
  end
end

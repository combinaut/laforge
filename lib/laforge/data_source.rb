module LaForge
  # `DataSource` is a source of values, such as an importer or an editor, ranked against the others by precedence
  class DataSource < ActiveRecord::Base
    self.table_name = "laforge_data_sources"

    has_many :data_entries, class_name: 'LaForge::DataEntry'
    has_many :precedence_rules, class_name: 'LaForge::PrecedenceRule', foreign_key: :source_id, dependent: :delete_all
    after_destroy { PrecedenceCache.clear } # its rules are deleted without the callbacks that clear the cache
    after_create { LaForge.place_in_rulesets(self) }
    after_save { saved_change_to_active? ? PrecedenceCache.clear : PrecedenceCache.delete(:sources) }
    after_rollback { PrecedenceCache.clear } # so no forge or `precedence_order` sees an undone change to a source
    has_one :global_precedence_rule, -> { global }, class_name: 'LaForge::PrecedenceRule', foreign_key: :source_id, autosave: true, inverse_of: :source

    validates :key, presence: true, uniqueness: { case_sensitive: false }
    validates :key, format: { without: /\A\d+\z/, message: 'is all digits, which LaForge reads as a source id; add a letter' }
    validates :precedence, presence: true, numericality: { only_integer: true, allow_nil: true }
    validate :precedence_is_unique
    validate :precedence_is_free_in_rulesets, if: :new_record? # not `on: :create`, which a custom validation context skips

    scope :active, -> { where(active: true) }
    scope :inactive, -> { where(active: false) }

    # Returns the ids of the inactive sources, through `PrecedenceCache`. Forging leaves out an inactive source's
    # entries as if it had none. Its entries are kept and recording still writes them, so activating the source again
    # and forging restores what it says.
    def self.inactive_ids
      PrecedenceCache.fetch(:inactive_sources) { inactive.ids }
    end

    # Sources from the highest global precedence to the lowest, leaving out any source without one
    scope :by_precedence, -> { joins(:global_precedence_rule).order(PrecedenceRule.arel_table[:precedence].desc) }

    def self.maximum_precedence
      PrecedenceRule.global.maximum(:precedence)
    end

    # @api private
    # Returns the active sources highest-ranked first by `resolver` for the attribute on `record`, or on a record with
    # no rules of its own when `record` is nil, as [{ source:, level:, precedence:, ruleset: }], and with
    # `include_inactive`, the inactive sources too, each where it would rank if active. A source's level is that of the
    # most specific rule ranking it (see `PrecedenceRule::LEVELS`), which is below a rule of the record's own where
    # `LaForge.skip_record_levels?` skips it, its precedence is that rule's, and its ruleset is `resolver.ruleset_at`
    # the level. Sources that rank equally come in id order. A source with no rule at any level,
    # such as one without a global precedence, comes last with a nil level and precedence. `member_key` ranks for one
    # member of a tracked association (see `PrecedenceRule::Resolver#rank`).
    def self.precedence_order(attribute, resolver:, record: nil, include_inactive: false, member_key: PrecedenceRule::ANY_MEMBER)
      ranked = sources_to_rank(include_inactive).map { |source| [source, resolver.rank(record, attribute.to_s, source.id, member_key: member_key)] }.sort_by { |source, rank| rank.map(&:-@) + [source.id] }
      ranked.map do |source, rank|
        index = rank.index { |precedence| precedence != -Float::INFINITY }
        level = index && PrecedenceRule::LEVELS[index]
        { source: source, level: level, precedence: (rank[index] if index), ruleset: (resolver.ruleset_at(level) if level) }
      end
    end

    # Returns the source's global precedence, or nil when it has none
    def precedence
      global_precedence_rule&.precedence
    end

    def precedence=(value)
      (global_precedence_rule || build_global_precedence_rule).precedence = value
    end

    def self.normalize_source_ids(sources)
      Array.wrap(sources).map { |source| normalize_source_id(source) }
    end

    # Returns the id of a source given as an id, an all-digit id string, a key as a String or Symbol, or a DataSource. A
    # Symbol is looked up as its String. A String is an id only when it is all digits, so a key such as "channel_2" is
    # looked up by key. Raises `Invalid` for a key no source has, and for any other value.
    def self.normalize_source_id(source)
      case source
      when Integer
        source
      when Symbol
        normalize_source_id(source.to_s)
      when /\A\d+\z/
        source.to_i
      when String
        data_source = find_by_key(source)
        return data_source.id if data_source.present?
        raise Invalid, "Could not find a DataSource with the key #{source.inspect}. Create it with LaForge::DataSource.create!(key: #{source.inspect}, precedence: ...), or pass the key of an existing source"
      when DataSource
        source.id
      else
        raise Invalid, "Could not find a DataSource from #{source.inspect}, a #{source.class}. Pass a DataSource, its id, or its key"
      end
    end

    # Returns the source with `key`, or nil. Raises, naming the generator to run, when the table has no `key` column, as
    # on an install from 1.1 or earlier until it runs the migration `laforge:source_key` creates.
    def self.find_by_key(key)
      find_by(key: key)
    rescue ::ActiveRecord::StatementInvalid
      raise if with_connection { |connection| connection.column_exists?(table_name, :key) }

      raise ::ActiveRecord::MigrationError, "#{table_name} has no key column. Run `rails generate laforge:source_key` and `rails db:migrate`, which rename its name column to key"
    end

    # Returns the sources `precedence_order` ranks. Inside `LaForge.with_precedence_cache` it reads every source once and
    # returns new instances at each call, so a change made in memory to one returned earlier reaches no later caller. A
    # call made in a scope, such as inside `DataSource.where(...).scoping`, reads its own sources, as outside the block,
    # so the list it caches is never a scope's.
    def self.sources_to_rank(include_inactive)
      return (include_inactive ? all : active).to_a unless PrecedenceCache.active? && current_scope.nil?

      rows = PrecedenceCache.fetch(:sources) { with_connection { |connection| connection.select_all(all.arel, "#{name} Load") } }
      sources = rows.map { |row| instantiate(row) }
      include_inactive ? sources : sources.select(&:active?)
    end
    private_class_method :sources_to_rank

    # EXCEPTIONS
    class Invalid < StandardError; end

    private

    def precedence_is_unique
      return if precedence.nil?

      taken = PrecedenceRule.global.where(precedence: precedence)
      taken = taken.where.not(source_id: id) if persisted?
      errors.add(:precedence, :taken) if taken.exists?
    end

    # Adds an error when another source holds the precedence in a ruleset in use, since a new source takes it in every
    # ruleset (see `LaForge.place_in_rulesets`)
    def precedence_is_free_in_rulesets
      return if precedence.nil?

      taken = LaForge.precedence_taken_in_rulesets(precedence)
      errors.add(:precedence, taken) if taken
    end
  end

  # Set and save the global precedence order, highest first, in the base rules or in a ruleset. Sources not listed rank
  # below the listed ones in their current order, and sources without a global precedence come last. Every source's
  # global precedence is renumbered, from the number of sources down to 1.
  def self.update_precedence_order(sources, ruleset: nil)
    ruleset = PrecedenceRule.ruleset_name(ruleset, where: 'LaForge.update_precedence_order')
    listed = DataSource.normalize_source_ids(sources)

    DataSource.transaction do
      fork_ruleset(ruleset) unless ruleset == PrecedenceRule::BASE
      globals = PrecedenceRule.global.in_ruleset(ruleset)
      order = listed + globals.order(precedence: :desc).pluck(:source_id).reject { |id| listed.include?(id) }
      order += DataSource.where.not(id: order).ids # sources without a global precedence there yet

      rules = order.map { |id| globals.find_or_initialize_by(source_id: id) }
      clear = [globals.maximum(:precedence) || 0, order.size].max + 1
      rules.each_with_index { |rule, index| rule.update!(precedence: clear + index) } # clear of the unique index first
      rules.each_with_index { |rule, index| rule.update!(precedence: order.size - index) }
    end
  end
end

module LaForge
  # `PrecedenceRule` is one rule ranking a source's values at one of six levels, from most to least specific:
  #
  #   record_type  record_id  attribute_name  member_key   applies to
  #   'Place'      1          'tenants'       '{"id":7}'   one member of a tracked association of one record
  #   'Tenant'     1          'name'          ''           one attribute of one record
  #   'Tenant'     1          ''              ''           every attribute of one record
  #   'Tenant'     0          'name'          ''           one attribute of every record of a model
  #   'Tenant'     0          ''              ''           every attribute of every record of a model
  #   ''           0          ''              ''           everything (the source's global precedence)
  #
  # The first three levels are a record's own rules, and the next two a model's model-wide rules. A value's effective
  # precedence is that of the most specific rule for its record, attribute and source. `LEVELS` names the levels in
  # this order. A record's own rules are skipped for an attribute where `LaForge.skip_record_levels?` says so, though
  # they stay stored.
  #
  # A rule for one member of a tracked association ranks the member lists that decide that member's membership, and
  # nothing else, so the member's own attributes follow the member's own rules. `member_key` holds the member's key hash
  # as JSON (see `AssociationConfig#rule_key`), and `ANY_MEMBER` on every other rule. A record's `precedence_rules`
  # hold both, read with one query, and `Precedence#member_precedence_rules` returns those on single members.
  #
  # Sources rank by level first. A source with a rule at a more specific level outranks every source whose most specific
  # rule is less specific, precedences are compared only within a level, and global precedence breaks a tie. A
  # precedence order is the order of sources at one level, highest first, as `update_precedence_order` sets it. The
  # sources it lists rank above the rest, which keep the order of the next less specific level.
  #
  # Model-wide and global rules are base rules or belong to a ruleset (see `lib/laforge/rulesets.rb`), and a record's
  # own rules are stored as base rules but apply whatever its ruleset. `ruleset` holds the ruleset's name, or `BASE`.
  #
  # "Any" is stored as `ANY_TYPE`, `ANY_ID` or `ANY_ATTRIBUTE` and never as NULL, which a unique index lets repeat, so
  # the unique index on the scope, source and ruleset covers every level. The generated `global_precedence` column holds
  # the precedence of global rules only, so a unique index on it and `ruleset` keeps the global order of the base rules,
  # and of each ruleset, free of ties.
  #
  # Only a record's own rules can expire (see Expiring), so the model-wide and global rules `PrecedenceCache` holds do
  # not depend on the time.
  class PrecedenceRule < ::ActiveRecord::Base
    self.table_name = "laforge_precedence_rules"
    include Expiring

    ANY_TYPE = ''.freeze
    ANY_ID = 0
    ANY_ATTRIBUTE = ''.freeze
    ANY_MEMBER = ''.freeze
    BASE = ''.freeze
    # LEVELS name the levels from most to least specific, each after the call that sets it, as :record for
    # `record.update_precedence_order(sources)` and :model_attribute for `Model.update_precedence_order(sources,
    # attribute:)`. RECORD_LEVELS are a record's own, whose rules belong to no ruleset.
    LEVELS = %i[member record_attribute record model_attribute model global].freeze
    RECORD_LEVELS = %i[member record_attribute record].freeze
    # RULESET_LENGTH bounds a ruleset's name so the unique index on the scope, source and ruleset stays within MySQL's
    # 3072-byte index limit under utf8mb4, alongside the two 255-character strings
    RULESET_LENGTH = 100
    # MEMBER_KEY_LENGTH bounds a member key's JSON for the same index, which takes `member_key` too
    MEMBER_KEY_LENGTH = 150

    # CHANGED is the `ActiveSupport::Notifications` event published when a rule is created, its precedence or expiry
    # changes, or it is destroyed, so an application can act on a rule change, such as giving a related rule the same
    # expiry (see `publish_change`). It is published once the transaction commits, and not at all if it rolls back. An
    # expiry on a source that fires sets `expires_at`, which is published when the rule is saved, and a rule expiring at
    # its time publishes nothing. Writes that skip callbacks publish nothing: the rules `LaForge.merge` moves to the
    # survivor, `LaForge.fork_ruleset`, `LaForge.reset_ruleset`, and rules deleted with their record or source. A rule
    # `LaForge.merge` destroys because it conflicts publishes as any destroyed rule does.
    CHANGED = 'precedence_rule_changed.laforge'.freeze

    belongs_to :source, class_name: 'LaForge::DataSource'

    # `global` and `for_model` return base rules only. Chain `in_ruleset` to return a ruleset's, as in
    # `global.in_ruleset('north')`.
    scope :global, -> { where(record_type: ANY_TYPE, record_id: ANY_ID, attribute_name: ANY_ATTRIBUTE, ruleset: BASE) }
    scope :for_model, ->(model) { where(record_type: model_type(model), record_id: ANY_ID, ruleset: BASE) }
    scope :for_records, ->(model) { where(record_type: model_type(model)).where.not(record_id: ANY_ID) }
    scope :in_ruleset, ->(ruleset) { rewhere(ruleset: ruleset) }

    validates :precedence, presence: true, numericality: { only_integer: true }
    validates :source_id, uniqueness: { scope: %i[record_type record_id attribute_name member_key ruleset] }
    validates :precedence, uniqueness: { scope: :ruleset, conditions: -> { where(record_type: ANY_TYPE) } }, if: -> { global? && ruleset != BASE }
    validate :global_rule_names_no_record_or_attribute
    validate :expires_only_on_one_record
    validate :member_rule_names_one_record_and_attribute
    # Checked on update too, as `update!(ruleset:)` or `update!(record_id:)` could otherwise move a rule where LaForge
    # would never write it
    validate :ruleset_written_through_laforge, if: -> { will_save_change_to_ruleset? || will_save_change_to_record_id? }

    # A rule change clears the precedence cache at once, so later forges in the same transaction see it, and a rollback
    # clears it again, so no forge sees the undone change. Renaming the member a rule is on changes no precedence.
    after_save { PrecedenceCache.clear if (saved_changes.keys - %w[member_key updated_at]).any? }
    after_destroy { PrecedenceCache.clear }
    after_rollback { PrecedenceCache.clear }

    after_save do
      if previously_new_record? || saved_change_to_precedence? || Expiring::COLUMNS.any? { |column| saved_change_to_attribute?(column) }
        PrecedenceRule.publish_change(self, precedence_was: precedence_before_last_save, precedence: precedence)
      end
    end
    after_destroy { PrecedenceRule.publish_change(self, precedence_was: precedence, precedence: nil, destroyed: true) }

    attribute :record_type, default: ANY_TYPE
    attribute :record_id, default: ANY_ID
    attribute :attribute_name, default: ANY_ATTRIBUTE
    attribute :member_key, default: ANY_MEMBER
    attribute :ruleset, default: BASE

    def self.model_type(model)
      model.base_class.polymorphic_name
    end

    # Returns the stored name for a `ruleset:` argument, as a String stripped of surrounding whitespace, and `BASE` for
    # nil or a blank name. Raises, naming `where`, for anything but a String, Symbol or nil, and for a name longer than
    # `RULESET_LENGTH`.
    def self.ruleset_name(ruleset, where:)
      unless ruleset.nil? || ruleset.is_a?(String) || ruleset.is_a?(Symbol)
        raise ArgumentError, "#{where}: ruleset: must be a String or Symbol naming the ruleset, or nil for the base rules, not #{ruleset.class} #{ruleset.inspect}"
      end

      name = ruleset.to_s.strip
      raise ArgumentError, "#{where}: ruleset: #{name.inspect} is longer than #{RULESET_LENGTH} characters; pass a shorter name" if name.length > RULESET_LENGTH

      name
    end

    # Returns whether the ruleset is in use, and false for `BASE`
    def self.ruleset_in_use?(ruleset)
      return false if ruleset == BASE

      PrecedenceCache.fetch([:ruleset, ruleset]) { where(ruleset: ruleset).exists? }
    end

    # Publishes CHANGED for the rule once the current transaction commits. The payload is taken now. It holds:
    # - rule: the PrecedenceRule
    # - record_type, record_id, attribute_name, source_id: the rule's, with `ANY_TYPE`, `ANY_ID` and `ANY_ATTRIBUTE` for
    #   "any"
    # - member_key: the member's key hash for a rule on one member, such as `{ 'id' => 7 }`, and nil otherwise
    # - ruleset: the ruleset's name, or nil for the base rules
    # - level: one of `LEVELS` (see `level`)
    # - precedence_was, precedence: its precedence before and after the write, nil where there was none
    # - destroyed: whether the write destroyed it
    # - expires_at, expires_on_source_id, expires_when: its expiry after the write
    def self.publish_change(rule, precedence_was:, precedence:, destroyed: false)
      payload = { rule: rule, record_type: rule.record_type, record_id: rule.record_id, attribute_name: rule.attribute_name, member_key: rule.member_key_hash,
                  source_id: rule.source_id, ruleset: (rule.ruleset unless rule.ruleset == BASE), level: rule.level,
                  precedence_was: precedence_was, precedence: precedence, destroyed: destroyed,
                  expires_at: rule.expires_at, expires_on_source_id: rule.expires_on_source_id, expires_when: rule.expires_when }
      ::ActiveRecord::Base.current_transaction.after_commit { ActiveSupport::Notifications.instrument(CHANGED, payload) }
    end

    def global?
      record_type == ANY_TYPE
    end

    # Returns the rules in `scope` as `{ [record_id, attribute_name, source_id] => precedence }`, for `Resolver` to
    # look up
    def self.index_for(scope)
      scope.pluck(:record_id, :attribute_name, :source_id, :precedence).to_h { |record_id, attribute_name, source_id, precedence| [[record_id, attribute_name, source_id], precedence] }
    end

    # @api private
    # Used to rank a source's value for one attribute of a record. It reads a model's model-wide rules and the global
    # rules once, through `PrecedenceCache`, and takes a record's own rules from its in-memory association, so unsaved
    # rules count, and rules marked for destruction or expired do not. The model-wide and global rules are those of the
    # ruleset given when it is in use, and the base rules otherwise. It checks a Symbol `skip_record_levels` names when
    # made, as at each forge of a record, so `rank` asks the setting unchecked.
    class Resolver
      # The ruleset it ranks by, or nil when it ranks by the base rules
      attr_reader :ruleset

      def initialize(model, ruleset: nil)
        @model = model
        @groups = model.respond_to?(:laforge) ? model.laforge : nil
        LaForge.assert_skip_record_levels_method!(model) if @groups
        @ruleset = ruleset if ruleset.present? && PrecedenceRule.ruleset_in_use?(ruleset)
        stored = @ruleset || BASE
        type = PrecedenceRule.model_type(model)
        @model_rules = PrecedenceCache.fetch([:model, type, stored]) { PrecedenceRule.index_for(PrecedenceRule.for_model(model).in_ruleset(stored)) }
        @global_rules = PrecedenceCache.fetch([:global, stored]) { PrecedenceRule.index_for(PrecedenceRule.global.in_ruleset(stored)) }
      end

      # Returns the source's rank for the attribute on `record`, which compares with `<=>` to other sources' ranks for
      # the same attribute and record. It holds a precedence for each of `LEVELS`, in order: the global level's is the
      # source's global precedence, the level of the source's most specific other rule has that rule's, and the rest
      # `-Float::INFINITY`. A source with only a model-wide rule of 3 and a global precedence of 7 ranks
      # `[-Infinity, -Infinity, -Infinity, -Infinity, 3, 7]`. A nil `record` has no rules of its own. `member_key`, a
      # member key as `AssociationConfig#rule_key` stores it, ranks for that member of the tracked association
      # `attribute_name`, by the record's rules for that member first. A record's own rules, those for single members
      # among them, are skipped where `LaForge.skip_record_levels?` says so, which is asked only when the record has one
      # for the attribute and source, and at each call, as the answer can change between forges. For `ANY_ATTRIBUTE`,
      # the rules for every attribute are the only ones, so the levels for one attribute stay empty and nothing is
      # asked.
      def rank(record, attribute_name, source_id, member_key: ANY_MEMBER)
        attribute_name = rule_name(attribute_name)
        one_attribute = attribute_name != ANY_ATTRIBUTE
        own = { member: (member_rule(record, attribute_name, member_key, source_id) if one_attribute && member_key != ANY_MEMBER),
                record_attribute: (record_rule(record, attribute_name, source_id) if one_attribute), record: record_rule(record, ANY_ATTRIBUTE, source_id) }
        own = {} if own.values.any? && one_attribute && LaForge.skip_record_levels?(record, attribute_name)
        rules = { **own, model_attribute: (@model_rules[[ANY_ID, attribute_name, source_id]] if one_attribute), model: @model_rules[[ANY_ID, ANY_ATTRIBUTE, source_id]] }
        specific = LEVELS.find { |level| rules[level] }
        LEVELS.map { |level| level == :global ? global_precedence(source_id) : (level == specific ? rules[level] : -Float::INFINITY) }
      end

      # Returns the ruleset the rules at `level` come from, which is nil for the base rules and for a record's own levels
      def ruleset_at(level)
        ruleset unless RECORD_LEVELS.include?(level)
      end

      # Returns the precedence of the source's most specific rule for the attribute on `record`, which is the first
      # level of its `rank` with one, or its global precedence (see `global_precedence`) when it has no other
      def precedence(record, attribute_name, source_id)
        rank(record, attribute_name, source_id).find { |precedence| precedence != -Float::INFINITY } || -Float::INFINITY
      end

      # Returns the source's global precedence, or `-Float::INFINITY` when it has none, as for the entries of a deleted
      # source, so that source ranks below every other
      def global_precedence(source_id)
        @global_rules[[ANY_ID, ANY_ATTRIBUTE, source_id]] || -Float::INFINITY
      end

      private

      # Returns the name an attribute's rules are stored under, which is its attribute group's name when it is in one
      def rule_name(attribute_name)
        @groups&.group_of(attribute_name) || attribute_name.to_s
      end

      def record_rule(record, attribute_name, source_id)
        return unless record.respond_to?(:precedence_rules)

        record.precedence_rules.find { |rule| rule.counts? && rule.attribute_name == attribute_name && rule.member_key == ANY_MEMBER && rule.source_id == source_id }&.precedence
      end

      def member_rule(record, attribute_name, member_key, source_id)
        return unless record.respond_to?(:precedence_rules)

        record.precedence_rules.find { |rule| rule.counts? && rule.attribute_name == attribute_name && rule.member_key == member_key && rule.source_id == source_id }&.precedence
      end
    end

    # Returns the level the rule is at, one of `LEVELS`
    def level
      return :global if global?
      return attribute_name == ANY_ATTRIBUTE ? :model : :model_attribute if record_id == ANY_ID
      return :member if member_key != ANY_MEMBER

      attribute_name == ANY_ATTRIBUTE ? :record : :record_attribute
    end

    # Returns the member's key hash for a rule on one member, and nil for any other rule
    def member_key_hash
      JSON.parse(member_key) unless member_key == ANY_MEMBER
    end

    # Whether a forge ranks by the rule, which it doesn't once the rule is marked for destruction or expired
    def counts?
      !marked_for_destruction? && !expired?
    end

    private

    def global_rule_names_no_record_or_attribute
      return unless record_type == ANY_TYPE && (record_id != ANY_ID || attribute_name != ANY_ATTRIBUTE)

      errors.add(:base, 'a global rule cannot name a record or attribute')
    end

    # Raises for a rule on one record given a ruleset, and for a rule in a ruleset not yet in use, which LaForge forks
    # before writing its first rule
    def ruleset_written_through_laforge
      return if ruleset == BASE

      if record_id != ANY_ID
        raise ArgumentError, "A precedence rule on one record belongs to the base rules, not ruleset #{ruleset.inspect}: a record's own rules apply whatever its ruleset. Leave out ruleset:"
      end
      return if PrecedenceRule.where(ruleset: ruleset).exists?

      raise ArgumentError, "Ruleset #{ruleset.inspect} has no rules yet, and its first rule copies the base rules into it. Write it with Model.update_precedence_order(..., ruleset:) " \
                           'or LaForge.update_precedence_order(..., ruleset:), or call LaForge.fork_ruleset first'
    end

    # Raises for a rule on one member that is not on one record and one attribute, or that expires on a source, since
    # membership expires only at a time (see Expiring)
    def member_rule_names_one_record_and_attribute
      return if member_key == ANY_MEMBER

      raise ArgumentError, 'A precedence rule on one member belongs to one record and one tracked association. Set it with record.update_precedence_order(sources, attribute:, member:)' if record_id == ANY_ID || attribute_name == ANY_ATTRIBUTE
      return if expires_on_source_id.nil?

      raise ArgumentError, "A precedence rule on one member of #{record_type}##{attribute_name} expires only at a time, as membership does. Pass expires_at:, and leave out expires_on:"
    end

    def expires_only_on_one_record
      return if record_id != ANY_ID || (expires_at.nil? && expires_on_source_id.nil?)

      rule = global? ? 'a global rule' : "a model-wide rule on #{record_type}"
      raise ArgumentError, "Only a precedence rule on one record can expire, and this is #{rule}. Model-wide and global rules are configuration: " \
                           'leave out expires_at and expires_on_source, and set the order again when it should change, or set the rule on each record'
    end
  end
end

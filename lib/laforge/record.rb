module LaForge
  # `Record` is used to record, forge and rank one laforged record, reached through `record.laforge`. Each laforged
  # model has its own subclass, reached through `Model.laforge`, whose class methods act on the model. The model
  # delegates `API` and `CLASS_API` to them, so `place.forge!` is `place.laforge.forge!`. The methods marked
  # `@api private` are the low-level ones LaForge's own objects call.
  class Record
    include AttributeGroups
    include Recording
    include Forging
    include Precedence
    include Inspection

    # What `laforged` declared on the model:
    # - model: the laforged model
    # - associations: { name => AssociationConfig } for its tracked associations
    # - attribute_groups: { group name => [attribute names] }
    # - ruleset_selector: its own ruleset selector (see Rulesets)
    # - skip_record_levels: its own setting for which records' own rules are skipped (see `LaForge.skip_record_levels`)
    # - match_by: { attribute name => proc giving a value's match value } (see ValueMatcher)
    # - value_matchers: { attribute name => ValueMatcher }, filled as matchers are first used
    class_attribute :model, :associations, :attribute_groups, :ruleset_selector, :skip_record_levels, :match_by, :value_matchers, instance_writer: false, instance_predicate: false
    self.associations = {}
    self.attribute_groups = {}
    self.match_by = {}
    self.value_matchers = {}

    API = [Recording::API, Forging::API, Precedence::API, Inspection::API].flatten.uniq.freeze
    CLASS_API = [Precedence::CLASS_API, Inspection::CLASS_API].flatten.uniq.freeze

    class << self
      # @api private
      # Returns { name => AssociationConfig } as `laforged` declared them, which `associations` resolves. The alias holds
      # for subclasses because Active Support 8.1, the gemspec's floor, defines a class attribute's reader once, here,
      # reading a value each subclass sets apart.
      alias_method :declared_associations, :associations

      # Returns { name => AssociationConfig } for the model's tracked associations, each resolved (see
      # `AssociationConfig#resolve!`). Recording, forging and inspecting all read them here, so the first recording or
      # forge on the model raises for any of its tracked associations that only the database or the member's class
      # shows is declared wrong, even when it records or forges only attributes.
      def associations
        declared_associations.each_value(&:resolve!)
      end

      # Adds what a `laforged` call declares to what the earlier calls declared, on the model or on a model it inherits
      # from. `associations` is { name => AssociationConfig }, and the rest are as `laforged` takes them. The attribute
      # groups and `match_by` are checked against everything declared (see `LaForge::ActiveRecord.attribute_groups` and
      # `.match_by`). Raises for a name an earlier call declared, and for a ruleset selector or `skip_record_levels`
      # other than an earlier call's, and then declares nothing. A subclass's call adds to what its parent had declared
      # by then, so what the parent declares afterwards does not reach that subclass. The writers are private, so no
      # caller replaces what another declared.
      def declare(associations:, attribute_groups:, ruleset_selector:, skip_record_levels:, match_by:)
        attribute_groups = attribute_groups.to_h
        match_by = match_by.to_h
        assert_not_declared!(:associations, associations, declared_associations)
        assert_not_declared!(:attribute_groups, attribute_groups, self.attribute_groups)
        assert_not_declared!(:match_by, match_by, self.match_by)
        assert_same_setting!(:ruleset_selector, ruleset_selector, 'ruleset selector')
        assert_same_setting!(:skip_record_levels, skip_record_levels, 'skip_record_levels setting')
        associations = declared_associations.merge(associations)
        groups = LaForge::ActiveRecord.attribute_groups(model, self.attribute_groups.merge(attribute_groups), associations.keys)
        match_values = LaForge::ActiveRecord.match_by(model, self.match_by.merge(match_by), associations.keys, groups)

        self.associations = associations
        self.attribute_groups = groups
        self.ruleset_selector = ruleset_selector unless ruleset_selector.nil?
        self.skip_record_levels = skip_record_levels unless skip_record_levels.nil?
        self.match_by = match_values
        self.value_matchers = {}
      end

      # Returns the AssociationConfig of the tracked association `name`. Raises InvalidAttributeName, naming the tracked
      # associations, when the model doesn't track `name`.
      def association(name)
        associations.fetch(name.to_s) do
          tracked = associations.any? ? "Pass one of #{associations.keys.join(', ')}, or declare" : 'Declare'
          raise InvalidAttributeName, "#{model.name}##{name} is not a tracked association. #{tracked} it with `laforged associations:`"
        end
      end

      # Returns the matcher for `attribute`, kept until `laforged` is called on the model again. The model's first one
      # checks that it has the attributes of its `match_by`, which `laforged` leaves to here because that reads its
      # columns.
      def value_matcher(attribute)
        value_matchers.fetch(attribute.to_s) do |name|
          match_by.each_key { |declared| ValueMatcher.assert_attribute!(model, declared) } if value_matchers.empty?
          value_matchers[name] = ValueMatcher.new(match_by[name])
        end
      end

      def inspect
        model ? "#{model.name}.laforge" : super
      end
      alias to_s inspect

      private :associations=, :attribute_groups=, :ruleset_selector=, :skip_record_levels=, :match_by=, :value_matchers=

      private

      # Raises when `declared`, what a `laforged` call gives `option`, has a name among `earlier`, what the earlier
      # calls declared for it, naming each one
      def assert_not_declared!(option, declared, earlier)
        names = declared.keys.map(&:to_s) & earlier.keys
        return if names.empty?

        raise ArgumentError, "#{model.name} `laforged #{option}:` declares #{names.join(', ')}, which #{earlier_call} already declared. " \
                             "Declare #{names.one? ? names.first : 'each'} in one call only"
      end

      # Raises when a `laforged` call gives `option`, a setting such as the ruleset selector, a value other than the one
      # the earlier calls declared. `described` names the setting in the error. Two procs are the same setting only when
      # they are the same object.
      def assert_same_setting!(option, value, described)
        earlier = public_send(option)
        return if value.nil? || earlier.nil? || value == earlier

        raise ArgumentError, "#{model.name} `laforged #{option}:` is #{value.inspect}, but #{earlier_call} declared #{earlier.inspect}. " \
                             "Declare #{model.name}'s #{described} in one call only"
      end

      # Returns the words an error uses for the `laforged` calls made before the one that raises
      def earlier_call
        superclass == Record ? 'an earlier `laforged` call' : "an earlier `laforged` call, on #{model.name} or a model it inherits from,"
      end
    end

    attr_reader :record

    def initialize(record)
      @record = record
    end

    # @api private
    # Returns the AssociationConfig of each tracked association a forge removed the record from, which its owner's save
    # removes. Destroying it then leaves that association's member lists as the forge left them (see
    # `TrackedAssociation.forgetting_destroyed`).
    def removed_by_forge
      @removed_by_forge ||= []
    end

    def inspect
      "#<#{self.class.inspect} #{record.class.name}##{record.id.inspect}>"
    end
  end
end

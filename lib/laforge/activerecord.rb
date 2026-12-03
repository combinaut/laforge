module LaForge
  # `LaForge::ActiveRecord` is used to declare a model laforged, with `laforged`
  module ActiveRecord
    extend ActiveSupport::Concern

    # Declares the model's data entries, data sources and precedence rules, with these options:
    # - associations: the has_many and has_one associations to track (see TrackedAssociation), as { name => options },
    #   each with the options AssociationConfig takes. An association with no options can be given by its name alone,
    #   so this is also one name, or a list of names and such hashes.
    # - attribute_groups: { name => [attributes] }, the model's attribute groups (see AttributeGroups)
    # - ruleset_selector: the model's own ruleset selector, in place of `LaForge.ruleset_selector`. It is a method name
    #   (Symbol), a Proc given the record, or false for the base rules.
    # - skip_record_levels: the model's own setting for which records' own precedence rules are skipped, in place of
    #   `LaForge.skip_record_levels`. It is a method name (Symbol), a Proc given the record and the attribute's name, or
    #   false to skip none.
    # - match_by: { attribute => proc }, each proc taking one value of the attribute and returning its match value (see
    #   ValueMatcher)
    # - never_clear: the attributes a call with `clear: true` leaves with their values, as one name or a list. A
    #   group's name stands for its attributes, and naming one attribute of a group leaves the whole group alone.
    #
    # A model can call it more than once, as when a concern it includes calls it too. Each call adds to what the earlier
    # calls declared, and raises as `Record.declare` does.
    def laforged(associations: {}, attribute_groups: {}, ruleset_selector: nil, skip_record_levels: nil, match_by: {}, never_clear: [])
      LaForge::ActiveRecord.assert_no_collisions!(self)
      LaForge.assert_ruleset_selector!(ruleset_selector, where: "#{name} laforged ruleset_selector:", model: true)
      LaForge.assert_skip_record_levels!(skip_record_levels, where: "#{name} laforged skip_record_levels:", model: true)
      configs = LaForge::ActiveRecord.association_options(self, associations).to_h { |name, options| [name, AssociationConfig.new(self, name, **options)] }
      LaForge::ActiveRecord.declare_model(self) unless include?(Model)

      laforge.declare(associations: configs, attribute_groups: attribute_groups, ruleset_selector: ruleset_selector, skip_record_levels: skip_record_levels, match_by: match_by,
                      never_clear: never_clear)
      configs.each_value { |config| TrackedAssociation.declare(self, config) }
    end

    # Raises when the model already has a method by a name `laforged` adds, naming each one. A method defined after
    # `laforged` is not checked, so a model can wrap LaForge's and call super. Nothing is checked when the model already
    # includes `Model`, as when `laforged` is called again.
    def self.assert_no_collisions!(model)
      return if model.include?(Model)

      instance = (Record::API + [:laforge]).select { |name| model.method_defined?(name) || model.private_method_defined?(name) }
      klass = (Record::CLASS_API + [:laforge]).select { |name| model.respond_to?(name) }
      return if instance.empty? && klass.empty?

      names = instance.map { |name| "##{name}" } + klass.map { |name| ".#{name}" }
      raise ArgumentError, "#{model.name} already defines #{names.join(', ')}, which would hide LaForge's of the same name. Rename #{model.name}'s " \
                           "#{names.one? ? 'method' : 'methods'}, or, to wrap LaForge's and call super, define #{names.one? ? 'it' : 'them'} after `laforged`"
    end

    # Returns what a `laforged` call gives `associations:` as { name => options }, names as strings. It is given as that
    # hash, as one name, or as a list of names and such hashes, and a name alone has no options. Raises for anything
    # else, and for an association named twice.
    def self.association_options(model, associations)
      Array.wrap(associations).each_with_object({}) do |item, result|
        unless item.is_a?(Hash) || item.is_a?(Symbol) || item.is_a?(String)
          raise ArgumentError, "#{model.name} `laforged associations:` takes a name, { name => options }, or a list of those, not #{item.inspect}"
        end

        (item.is_a?(Hash) ? item : { item => {} }).each do |name, options|
          raise ArgumentError, "#{model.name} `laforged associations:` names #{name} twice. Name it once, with all its options" if result.key?(name.to_s)

          result[name.to_s] = options
        end
      end
    end

    # Returns the attribute groups declared on a model as { group name => [attribute names] }, names as strings, given
    # the names of its tracked associations. Raises unless:
    # - each group names at least two distinct attributes
    # - no group is named like an attribute of any group
    # - no attribute is in two groups or is a tracked association
    def self.attribute_groups(model, groups, association_names)
      groups = groups.to_h { |name, attributes| [name.to_s, Array.wrap(attributes).map(&:to_s)] }
      seen = {}
      groups.each do |name, attributes|
        raise ArgumentError, "#{model.name} attribute group #{name} names #{attributes.size} attribute#{'s' unless attributes.one?}; a group needs at least two" if attributes.uniq.size < 2
        raise ArgumentError, "#{model.name} attribute group #{name} is named like one of its attributes; give the group its own name" if attributes.include?(name)

        attributes.each do |attribute|
          raise ArgumentError, "#{model.name}##{attribute} is in attribute groups #{seen[attribute]} and #{name}; an attribute belongs to one group at most" if seen[attribute]
          raise ArgumentError, "#{model.name}##{attribute} is a tracked association, which cannot be in an attribute group" if association_names.include?(attribute)

          seen[attribute] = name
        end
      end
      clash = groups.keys & seen.keys
      raise ArgumentError, "#{model.name} attribute group #{clash.first} is also an attribute of group #{seen[clash.first]}; give the group its own name" if clash.any?

      groups
    end

    # Returns the `match_by` declared on a model as { attribute name => proc }, names as strings, given the names of its
    # tracked associations and its attribute groups. Raises for a value that is not callable, and as
    # `ValueMatcher.assert_matchable!` does. Uses no database, so a model can load without one.
    def self.match_by(model, match_by, association_names, groups)
      match_by.to_h do |attribute, match_value|
        ValueMatcher.assert_matchable!(model, attribute, association_names, groups)
        raise ArgumentError, "#{model.name} match_by: #{attribute} must be a proc taking one value and returning its match value, not #{match_value.inspect}" unless match_value.respond_to?(:call)

        [attribute.to_s, match_value]
      end
    end

    # Returns the `never_clear` declared on a model as attribute names, given the names of its tracked associations and
    # its attribute groups, with a group's name replaced by its attributes. Raises for a tracked association, whose
    # members a call with `clear: true` reaches instead, and for a belongs_to, which is recorded as its foreign key. Uses
    # no database, so a model can load without one, and leaves whether the model has each attribute to
    # `assert_never_clear_attributes!`.
    def self.never_clear(model, never_clear, association_names, groups)
      Array.wrap(never_clear).flat_map do |attribute|
        name = attribute.to_s
        if association_names.include?(name)
          raise ArgumentError, "#{model.name} `laforged never_clear:` names #{name}, a tracked association. An expiry with clear: true returns no association to a default; " \
                               "it reaches the members instead. Name the member model's attributes in its own `laforged never_clear:`"
        end
        reflection = model.reflect_on_association(name)
        raise ArgumentError, "#{model.name}##{name} is recorded as #{reflection.foreign_key}; name #{reflection.foreign_key} in `laforged never_clear:` instead" if reflection&.belongs_to?

        groups.fetch(name) { [name] }
      end.uniq
    end

    # Raises unless `model` has each attribute its `never_clear` names, as a column or anything else with a setter.
    # Reads the model's columns, so it runs at the model's first clear, and from `LaForge.verify_declarations!`.
    def self.assert_never_clear_attributes!(model)
      unknown = model.laforge.never_clear.reject { |name| model.attribute_names.include?(name) || model.method_defined?("#{name}=") }
      return if unknown.empty?

      raise ArgumentError, "#{model.name} `laforged never_clear:` names #{unknown.to_sentence}, which #{unknown.one? ? 'is not an attribute' : 'are not attributes'} of #{model.name}. " \
                           'Name a column or an attribute with a setter'
    end

    # Makes the model laforged, which the first `laforged` call on it or on a model it inherits from does. The model's
    # save then makes its pending writes (see PendingWrites), having first taken from its loaded members the entries
    # forges withdrew, so it deletes them in one statement.
    def self.declare_model(model)
      model.include Model
      declare_data_associations(model)
      declare_scopes(model)
      model.before_save { laforge.pending_writes.take_withdrawn_entries }
      model.after_save { laforge.write_pending_writes! }
    end

    # Declares the model's associations to its data entries, data sources and precedence rules
    def self.declare_data_associations(model)
      model.has_many :data_entries, as: :record, dependent: :delete_all, autosave: true, class_name: 'LaForge::DataEntry' do
        # Returns the tombstones of the tracked association `name` (see Tombstone)
        def tombstones(name)
          proxy_association.owner.laforge.tombstones(name)
        end

        # Returns the expiries in the member lists of the tracked association `name` (see
        # Inspection#membership_expiries)
        def membership_expiries(name)
          proxy_association.owner.laforge.membership_expiries(name)
        end
      end
      model.has_many :data_sources, -> { distinct }, through: :data_entries, source: :source, class_name: 'LaForge::DataSource'
      model.has_many :precedence_rules, as: :record, dependent: :delete_all, autosave: true, class_name: 'LaForge::PrecedenceRule'
    end

    # Declares the scopes that find the model's records by the sources and attributes of their entries. Each scope tests
    # for an entry in a subquery of its own, so chained scopes all apply, and a record is returned once however many of
    # its entries match. A "without" scope returns the records with no such entry, so it includes records with no entries.
    def self.declare_scopes(model)
      model.scope :with_source, ->(source) { where(ActiveRecord.entry_exists(klass, DataEntry.with_source(source))) }
      model.scope :without_source, ->(source) { where.not(ActiveRecord.entry_exists(klass, DataEntry.with_source(source))) }
      model.scope :with_attribute, ->(attribute) { where(ActiveRecord.entry_exists(klass, DataEntry.with_attribute(attribute))) }
      model.scope :without_attribute, ->(attribute) { where.not(ActiveRecord.entry_exists(klass, DataEntry.with_attribute(attribute))) }
      model.scope :with_attribute_with_source, ->(attribute, source) { where(ActiveRecord.entry_exists(klass, DataEntry.with_attribute(attribute).with_source(source))) }
      model.scope :with_attribute_without_source, ->(attribute, source) { where(ActiveRecord.entry_exists(klass, DataEntry.with_attribute(attribute).without_source(source))) }
      model.scope :without_attribute_with_source, ->(attribute, source) { where.not(ActiveRecord.entry_exists(klass, DataEntry.with_attribute(attribute).with_source(source))) }
    end

    # Returns the condition that a record of `model` has one of `entries`
    def self.entry_exists(model, entries)
      entries.where(record_type: model.polymorphic_name).where(DataEntry.arel_table[:record_id].eq(model.arel_table[model.primary_key])).arel.exists
    end

    # Sets whether `record` is marked for destruction, which undoes an unsaved removal when `marked` is false. Active
    # Record offers no method to unmark a record, so this sets the flag `marked_for_destruction?` reads.
    def self.set_marked_for_destruction(record, marked)
      record.instance_variable_set(:@marked_for_destruction, marked)
    end

    # Used to give a laforged model its `laforge` and to delegate LaForge's methods to it
    module Model
      extend ActiveSupport::Concern

      delegate(*Record::API, to: :laforge)

      # Returns the record's `LaForge::Record`, through which LaForge records, forges and ranks it, made on first use
      def laforge
        @laforge ||= self.class.laforge.new(self)
      end

      # Also drops the record's `laforge`, so its pending writes go and the next ranking reads the model-wide and global
      # rules again
      def reload(*)
        @laforge = nil
        super
      end

      # Gives a duplicate its own `laforge`, bound to the duplicate
      def initialize_dup(*)
        @laforge = nil
        super
      end

      class_methods do
        delegate(*Record::CLASS_API, to: :laforge)

        # Returns the model's own subclass of LaForge::Record, made on first use. A subclass of a laforged model gets a
        # subclass of its parent's, so it keeps what `laforged` declared on the parent.
        def laforge
          @laforge ||= Class.new(superclass.respond_to?(:laforge) ? superclass.laforge : Record).tap { |klass| klass.model = self }
        end
      end
    end
  end

  class InvalidAttributeName < ArgumentError; end
  class InvalidValue < StandardError; end
  class DuplicateMemberKey < StandardError; end
end

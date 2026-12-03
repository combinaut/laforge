module LaForge
  # `DeclarationError` is raised by `LaForge.verify_declarations!` when `laforged` declarations are invalid, with what
  # each check raised in `errors`.
  class DeclarationError < ArgumentError
    attr_reader :errors

    def initialize(errors)
      @errors = errors
      super(errors.one? ? errors.first.message : "#{errors.size} laforged declarations are invalid:\n#{errors.map { |error| "- #{error.message}" }.join("\n")}")
    end
  end

  class << self
    # Runs the checks `laforged` leaves to first use, for `models`, or else for every laforged model that is loaded, so
    # an application can raise their errors when it chooses, such as from a spec after eager loading or from a deploy
    # check after migrating. They are the checks that read the database, and the check that a `skip_record_levels`
    # method name names a public method of the model taking the attribute's name, which may be defined after `laforged`.
    # Raises a `DeclarationError` listing what each failed check raised. Only `ArgumentError`, which the checks raise,
    # is collected, so another error, such as one connecting to the database, passes straight through. Raises an
    # `ArgumentError` for a model that is not laforged. LaForge never calls it itself.
    def verify_declarations!(*models)
      models.each do |model|
        next if model.is_a?(Class) && model.include?(ActiveRecord::Model)

        raise ArgumentError, "LaForge.verify_declarations! takes laforged models, not #{model.is_a?(Module) ? model.name : model.inspect}. Declare `laforged` on the model, or pass no models to verify every loaded one"
      end
      models = loaded_laforged_models if models.empty?
      errors = models.flat_map { |model| declaration_errors(model) }.uniq(&:message)
      raise DeclarationError, errors if errors.any?
    end

    private

    # Returns the laforged models that are loaded, leaving out a class its name no longer names, such as one a reload
    # replaced
    def loaded_laforged_models
      ::ActiveRecord::Base.descendants.select do |model|
        model.include?(ActiveRecord::Model) && model.name && Object.const_defined?(model.name) && Object.const_get(model.name).equal?(model)
      end
    end

    # Returns what the checks of `model`'s declaration raised, by reading what each guards as its first use would
    def declaration_errors(model)
      checks = model.laforge.declared_associations.each_value.map { |config| -> { config.resolve! } }
      checks += model.laforge.match_by.each_key.map { |attribute| -> { ValueMatcher.assert_attribute!(model, attribute) } }
      checks << -> { LaForge.assert_skip_record_levels_method!(model) }
      checks << -> { LaForge::ActiveRecord.assert_never_clear_attributes!(model) }
      checks.filter_map do |check|
        check.call
        nil
      rescue ArgumentError => e
        e
      end
    end
  end
end

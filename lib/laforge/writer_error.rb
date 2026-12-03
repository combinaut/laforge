module LaForge
  # `WriterError` is raised once a forge has assigned every forged value, when writers of the record raised for the
  # values they were assigned. `forge`, `forge!` and `forge_diff(through_setters: true)` raise it, and so does a call
  # with `clear: true` when writers raise for the defaults it assigns.
  #
  # - `record`: the record forged
  # - `errors`: { attribute name => what its writer raised }, in the order the forge assigned them, such as an
  #   application turns into validation errors
  # - `values`: { attribute name => the forged value the writer was assigned }
  # - `sources`: { attribute name => the source that value came from }
  class WriterError < StandardError
    attr_reader :record, :errors, :values, :sources

    # `failures` is { attribute name => { error:, value:, source: } }. With `defaults`, the values are defaults a call
    # with `clear: true` assigned, and the source is the one it expired.
    def initialize(record, failures, defaults: false)
      @record = record
      @errors = failures.transform_values { |failure| failure[:error] }
      @values = failures.transform_values { |failure| failure[:value] }
      @sources = failures.transform_values { |failure| failure[:source] }

      raised = failures.map do |attribute_name, failure|
        given = defaults ? "its default #{failure[:value].inspect}, as #{failure[:source].key} stopped providing it," : "#{failure[:value].inspect} from #{failure[:source].key}"
        "#{record.class.name}##{attribute_name}= given #{given} raised #{failure[:error].class.name} (#{failure[:error].message})"
      end
      return super(defaults_message(record, failures, raised)) if defaults

      super("#{failures.one? ? 'A writer' : "#{failures.size} writers"} of #{record.class.name} #{record.id.inspect} raised while a forge assigned the forged values: " \
            "#{raised.join('; ')}. Record #{failures.one? ? 'a value the writer takes' : 'values the writers take'}, or rescue LaForge::WriterError and read its errors")
    end

    private

    def defaults_message(record, failures, raised)
      "#{failures.one? ? 'A writer' : "#{failures.size} writers"} of #{record.class.name} #{record.id.inspect} raised while a call with clear: true returned attributes to their defaults: " \
        "#{raised.join('; ')}. Name #{failures.one? ? 'the attribute' : 'the attributes'} in #{record.class.name}'s `laforged never_clear:`, have the writer take its default, " \
        'or rescue LaForge::WriterError and read its errors'
    end
  end
end

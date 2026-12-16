# LaForge

By [Combinaut](http://www.combinaut.com).

**LaForge** is a gem that makes it easy to build records using data from several data sources. It aims to facilitate
management of which data sources a record is assembled from, and to perform the actual data assembly in order to output
a record.

LaForge records each attribute's value as a data entry from every source that provides it. Sources can provide overlapping attributes, so LaForge combines these by using the value from the source with the highest precedence for that attribute.

Key features:

- Allows published content to be edited without those changes immediately being seen by visitors
- Can selectively update content without needing to sync the entire database with production

## Setup
1. Add **Laforge** to your Gemfile:

   ```ruby
   source "https://rubygems.pkg.github.com/combinaut" do
     gem "combinaut_laforge"
   end
   ```

   Installing the gem from GitHub Packages requires a classic GitHub personal access token with `read:packages`, even when the package is public. See the [GitHub RubyGems registry docs](https://docs.github.com/en/packages/working-with-a-github-packages-registry/working-with-the-rubygems-registry).

2. Create the tables:

  ```bash
    rails generate laforge:install
    rails db:migrate
  ```

  Upgrading an existing install? See [Upgrading](#upgrading).

3. Add laforge to your model.

  ```ruby
    # In your model
    class MyModel < ApplicationModel
      laforged
    end
  ```

### When a model calls `laforged` more than once

A concern can declare the models that include it laforged, and a model can then declare what it tracks in a call of its own. Each call adds to the earlier ones, whichever runs first, and a subclass's call adds to what its parent has declared by then.

  ```ruby
    module Mappable
      extend ActiveSupport::Concern

      included { laforged }
    end

    class Place < ApplicationRecord
      include Mappable

      has_many :tenants, as: :occupiable, dependent: :destroy

      laforged associations: :tenants
    end
  ```

Declare each association, attribute group and `match_by` attribute in one call only. `laforged` raises for a name an earlier call declared, and for a `ruleset_selector:` or `skip_record_levels:` other than the one an earlier call declared, rather than letting the last call replace the others.

### Checking declarations against the database

`laforged` reads no database, so an app loads its models, and can create or migrate its database, before the database exists. A declaration that only the database or the member's class shows is wrong, such as an `order_column:` that is not an integer column or an owner with a composite primary key, raises at the first recording or forge on the model instead, even one that records or forges only attributes. `LaForge.verify_declarations!` runs those checks now, for every laforged model that is loaded, or for the models you pass, and raises one `LaForge::DeclarationError` listing each failure, with every error in its `errors`. It also checks a `skip_record_levels:` method name, which the model may define after `laforged` (see [When records should follow the model's order for a while](#when-records-should-follow-the-models-order-for-a-while)).

```ruby
# spec/laforge_declarations_spec.rb
RSpec.describe 'laforged declarations' do
  it 'are valid' do
    Rails.application.eager_load!
    LaForge.verify_declarations!
  end
end
```

LaForge never calls it itself. Call it from a spec after eager loading, as above, or from a deploy check after migrating, rather than from an initializer. Initializers also run for the tasks that create or migrate the database, and without eager loading no model is loaded yet.

## Upgrading

If your Gemfile uses the old `laforge` gem name, change it to `combinaut_laforge`.

Upgrade in order, oldest first. From 0.0.1.alpha, follow [Upgrading from 0.0.1.alpha to 1.0](#upgrading-from-001alpha-to-10) before [Upgrading from 1.1](#upgrading-from-11), since its migrations read the sources' `name` column, which the upgrade from 1.1 renames to `key`.

### Upgrading from 1.3

1. Add `member_key` to `laforge_precedence_rules`, which holds the member a precedence order for one member of a tracked association ranks for (see [When one member needs its own order](#when-one-member-needs-its-own-order)). Every existing rule is for no one member. The migration replaces the unique index on the rules' scope and source with one that takes `member_key`. Deploy it before the code, since saving any rule writes the column, which fails until the column exists; reading rules works either way.

  ```bash
    rails generate laforge:member_precedence
    rails db:migrate
  ```

  A record's `precedence_rules` now include its orders for single members, whose `member_key` isn't `''`; `member_precedence_rules` returns those alone, and `source_precedences` leaves them out. Code that queries `LaForge::PrecedenceRule` for a record's rules, such as `LaForge::PrecedenceRule.for_records(Place)`, finds both, and tells them apart by `member_key`, `''` for every rule that isn't on one member. `precedence_order` and `LaForge::PrecedenceRule::LEVELS` have a new most specific level, `:member`.

### Upgrading from 1.2

1. Check that each tracked association's member model declares a `belongs_to` that points at the owner as the association does, such as `belongs_to :place` for `has_many :tenants`, or `belongs_to :occupiable, polymorphic: true` for `has_many :tenants, as: :occupiable`. Most models already do. LaForge finds a destroyed member's owner through it (see [When the application destroys a member](#when-the-application-destroys-a-member)). Without one, the owner's tracked associations raise when first used, naming the `belongs_to` to add.

  An association with `primary_key:` needs a `belongs_to` with the same `primary_key:`, even when the member model has another on the same foreign key, such as `belongs_to :place_by_number, class_name: 'Place', foreign_key: :place_id, primary_key: :number` beside `belongs_to :place`.

2. Give membership an expiry at a time where it should expire. An expiry on a source applies to values only, so a member list recorded with `expires_on:`, and a member included or excluded by an edit with it, now stay until the call's `expires_at:`, or for good without one, while the values recorded with them still expire on the source (see [Expiring one member](#expiring-one-member)). Member lists and edits stored with an expiry on a source before the upgrade no longer expire on it. Recording the source's member list again whole, with `mode: :complete` or `:partial`, clears it from the member list's entry, while an edit keeps the entry's expiry as it is. `LaForge::DataEntry.where(record_type: 'Place', attribute_name: 'tenants').where.not(expires_on_source_id: nil)` finds such entries for `Place#tenants`. A member an edit included or excluded with an expiry on a source alone is now permanent, and `membership_expiries` doesn't list it. An edit of the same member replaces it.

  Recording members with `expires_when: :matches` no longer raises, as the values take it, unless a `precedence:` comes with them, since the association's precedence has no value to compare. A complete list now excludes a member with `expires_on:` alone, as an exclusion that doesn't expire. `membership_expiries` no longer returns `expires_on_source_id`, and every item it returns has an `expires_at`.

### Upgrading from 1.1

1. Check the precedence of sources you create while rulesets are in use. A source created while rulesets are in use takes the precedence it is given in every ruleset, as in the base rules, rather than a place below each ruleset's lowest. Creating one now fails validation when another source holds that precedence in a ruleset. Pass a precedence that is free in every ruleset, or first move that source with `LaForge.update_source_precedence(..., ruleset:)` or reorder the ruleset with `LaForge.update_precedence_order(..., ruleset:)` (see [When the precedence is taken in a ruleset](#when-the-precedence-is-taken-in-a-ruleset)).

2. Rename the data sources' `name` column to `key`. LaForge looks a source up by it, so it holds an identifier that stays the same, such as `cadastre`. The migration makes it a required string of up to 255 characters with a unique index. Each key keeps the source's old name, so code that passes those names keeps working. To change a key, change every call that passes it at the same time. LaForge shows no labels, so an application that wants a label people can change adds its own column to `laforge_data_sources`.

  Before changing anything, the migration checks that every source has a name that isn't blank or all digits and is at most 255 characters long, and that no two sources share a name, compared as the column's collation compares them, which on MySQL's default collation ignores case and accents. It raises, naming the sources, if not. Rename those sources, and change the calls that pass their old names, then migrate again.

  ```bash
    rails generate laforge:source_key
    rails db:migrate
  ```

  Then rename `name` to `key` where you call LaForge, and in fixtures, factories and seeds that create sources. There are no aliases. Deploy the migration with that change, since code that reads `name` fails once the column is renamed. Error messages that named a source now print its key. `key` is a reserved word in MySQL, so raw SQL that names the column quotes it, as in `` `key` ``; Active Record quotes it for you.

  | Before | After |
  |---|---|
  | `DataSource.create!(name:)`, `source.name` | `DataSource.create!(key:)`, `source.key` |
  | `DataSource.find_by(name:)`, `DataSource.where(name:)`, `DataSource.order(:name)` | `DataSource.find_by(key:)`, `DataSource.where(key:)`, `DataSource.order(:key)` |
  | `where(laforge_data_sources: { name: })` | `where(laforge_data_sources: { key: })` |
  | `record.data_source_names` | `record.data_source_keys` |

Sources created before the upgrade keep the places they were given below each ruleset's lowest, and those numbers, such as 0 and -1, are taken there now. Review each ruleset's order with `precedence_order` for sources added while it was in use, and reorder it with `LaForge.update_precedence_order(..., ruleset:)` where they rank lower than you meant.

### Upgrading from 0.0.1.alpha to 1.0

1.0 requires Rails 8.1.4.1 or later. It depends on Active Model, Active Record, Active Support and Railties only, so an application that relied on LaForge to install or load the rest of Rails must depend on `rails` itself.

1. Move precedence into the precedence rules table. The migration moves each source's `priority` and each entry's `priority` into precedence rules and drops both columns. Before changing anything, it checks that every source has its own priority, that entries for the same record, attribute and source agree, and that every entry with a priority belongs to an existing source. It is reversible (see [Precedence](#precedence)).

  ```bash
    rails generate laforge:precedence_rules
    rails db:migrate
  ```

2. Add the columns 1.0 adds to LaForge's tables. Each generator creates one migration.
  - `laforge:recorded_at` adds `recorded_at` to data entries, filled from `updated_at`.
  - `laforge:active_sources` adds `active` to data sources, with every existing source active (see [Deactivating a source](#deactivating-a-source)).
  - `laforge:expiry` adds `expires_at` and `expires_on_source_id` to data entries and precedence rules, and `recorded_at` to precedence rules, filled from `updated_at`. Nothing expires until a change is made with an expiry (see [Expiring a change](#expiring-a-change)).
  - `laforge:rulesets` adds `ruleset` to precedence rules, with every existing rule a base rule, and adds it to both unique indexes on `laforge_precedence_rules` (see [Rulesets](#rulesets)). Going down deletes every ruleset's rules.
  - `laforge:expires_when` adds `expires_when` to data entries and precedence rules, with every existing change keeping the `changes` trigger (see [Expiring when a source agrees](#expiring-when-a-source-agrees)).

  ```bash
    rails generate laforge:recorded_at
    rails generate laforge:active_sources
    rails generate laforge:expiry
    rails generate laforge:rulesets
    rails generate laforge:expires_when
    rails db:migrate
  ```

3. Rename `priority` to `precedence` where you call LaForge. There are no aliases.

  | Before | After |
  |---|---|
  | `DataSource.create!(name:, priority:)`, `source.priority` | `DataSource.create!(name:, precedence:)`, `source.precedence` |
  | `record_data_entries(…, priority:)`, `record_data_entry(…, priority:)` | `record_data_entries(…, precedence:)`, `record_data_entry(…, precedence:)` |
  | `record.update_attribute_source_priority` | `record.update_attribute_source_precedence`, which also works before the source has an entry for the attribute |
  | `DataEntry#priority_with_fallback`, `DataEntry#source_priority` | `DataEntry#effective_precedence`, `DataEntry#source_precedence` |

4. Check the precedences set on one record. A source with a precedence for an attribute of one record, such as one given with `priority:` when recording, now outranks every source without one for that attribute of that record, whatever the numbers. Sources rank by the most specific level they have a rule at, and numbers are compared only within a level (see [Precedence](#precedence)). Where a per-record priority was meant to rank a source above some sources but not others, set an order that lists them all instead, such as `record.update_precedence_order([map_editor, cadastre, business_directory], attribute: :name)`.

5. Record `nil` where a removal was meant to blank an attribute. Removing entries inside `forge!` used to blank the removed attributes for that forge, and the next forge then fell back to lower sources. A forge now leaves removed entries out, so each attribute falls back to the next source straight away, or keeps its value where no other source has one (see [When a source stops providing a record](#when-a-source-stops-providing-a-record)). Where a source should blank what it provided, record `nil` for those attributes instead.

  ```ruby
    # Before
    place.forge! { place.remove_data_entries(attribute_names: %i[name phone_number], sources: business_directory) }

    # After
    place.record_data_entries({ name: nil, phone_number: nil }, business_directory)
    place.forge!
  ```

6. Record only values JSON can hold. Recording anything other than a string, symbol, number, boolean, date, time, `nil`, or an array or hash of those raises `LaForge::InvalidValue`, rather than storing whatever JSON makes of it. A saved record given for a `belongs_to` association is stored as its foreign key (see [belongs_to](#belongs_to)).

7. Record a form's `*_attributes` and `*_ids` as edits. They used to be recorded as attribute entries, which forging then assigned. They now raise `ArgumentError` unless recorded with `mode: :edit`, and `LaForge::InvalidAttributeName` for an association LaForge does not track (see [Recording a Rails form](#recording-a-rails-form)).

## Usage

1. Create some sources and rank them by precedence. A source with a higher precedence outranks one with a lower, so an
   attribute takes its value from the highest-ranked source that provides it. Each source needs a unique key, which LaForge
   looks it up by, and a unique precedence.

  ```ruby
    source1 = LaForge::DataSource.create(key: 'business_directory', precedence: 2)
    source2 = LaForge::DataSource.create(key: 'cadastre', precedence: 1)
  ```

2. Build a new model, or update an existing one with data from any of your sources.

  ```ruby
    foo = MyModel.new
    foo.record_data_entries({ height: 20, width: 5 }, source1)
    foo.record_data_entries({ height: 19, name: 'El Capitan' }, source2)
    foo.forge! # => Saves the model with the attributes { height: 20, width: 5, name: 'El Capitan' }
  ```

**Note:** Calling `record_data_entries` builds the Data Entries, but they are not persisted and the record's attributes not updated until `forge!` is called (or the record is saved).

3. Remove data for an existing model from any of your sources.
  ```ruby
    foo.forge! { foo.remove_data_entries(sources: source1) }
    # => Saves the model with the attributes { height: 19, width: 5, name: 'El Capitan' }
  ```

**Note:** calling `remove_data_entries` marks the Data Entries for destruction, and they are destroyed when the record is saved. A forge leaves marked entries out, so each removed attribute falls back to the next source, and an attribute no other source has an entry for keeps its value. In the example, `height` falls back to source2 and `width` keeps its value.

4. Blank data by recording `nil` for it. The source's `nil` outranks lower precedence sources as any value would, and keeps doing so at every later forge.
  ```ruby
    foo.record_data_entries({ height: nil, width: nil }, source1)
    foo.forge! # => Saves the model with the attributes { height: nil, width: nil, name: 'El Capitan' }
  ```

A source can be given as a `LaForge::DataSource`, its id, or its key, as a String or a Symbol. A key is stored and returned as a String, so `:cadastre` and `'cadastre'` name the same source. A key is looked up as the column's collation compares it, which on MySQL's default collation ignores case and accents, so `'Cadastre'` finds `cadastre`. A key can't be all digits, since LaForge reads an all-digit string as a source id. Looking a source up by a key that has no row raises `LaForge::DataSource::Invalid`.

Each of LaForge's methods on a model and its records is also reachable through `laforge`, as `place.laforge.forge!` or `Place.laforge.update_source_precedence(map_editor, 3)`, for code that keeps LaForge's methods apart from the model's own.

### Precedence

A source's precedence ranks its values everywhere, unless a more specific rule applies, as with selector specificity in CSS. Rules are kept in the `laforge_precedence_rules` table at five levels, from the most specific to the least, and a sixth, `:member`, more specific still, ranks the sources deciding one member of a tracked association (see [When one member needs its own order](#when-one-member-needs-its-own-order)). Set the sources' order at a level, and LaForge chooses the numbers.

| Level | Applies to | Set with |
|---|---|---|
| `:record_attribute` | One attribute of one record | `record.update_precedence_order([source2, source1], attribute: :height)` |
| `:record` | Every attribute of one record | `record.update_precedence_order([source2, source1])` |
| `:model_attribute` | One attribute of every record of a model | `MyModel.update_precedence_order([source2, source1], attribute: :height)` |
| `:model` | Every attribute of every record of a model | `MyModel.update_precedence_order([source2, source1])` |
| `:global` | Everything (the sources' global order) | `LaForge.update_precedence_order([source2, source1])` |

Each call replaces the order at its level. Leaving out `attribute:` sets the order for every attribute, and a blank `attribute:` raises, since it names none. Sources it doesn't list rank below the listed ones, in the order of the next less specific level, and `nil` or `[]` removes the order at that level only, so the next less specific level decides again. Removing a record's order for every attribute leaves its orders for single attributes, and the other way around, as with a model's. A record's orders are saved with the record, and also take `expires_at:`, `expires_on:` and `expires_when:` (see [Expiring a change](#expiring-a-change)). The others are saved at once, and the global order renumbers every source.

  ```ruby
    foo.update_precedence_order([source2], attribute: :height)    # this record's height
    foo.update_precedence_order([source1, source2])               # this record's other attributes
    foo.save!
    MyModel.update_precedence_order([source2], attribute: :width) # every record's width
    MyModel.update_precedence_order([source2, source1])           # every record, every attribute
    LaForge.update_precedence_order([source2, source1])           # the global order
  ```

Sources rank by level first. A source with a rule at a more specific level outranks every source whose most specific rule is at a less specific level, whatever the numbers; precedences only compare sources with rules at the same level. So a rule always puts its source above the sources without one at that level, and an order set at one level, such as one record's order for an attribute, puts the sources it lists above the rest, which keep the order of the next less specific level. A source added later lands below every order someone set.

`precedence_order` lists the active sources in rank order (see [Listing inactive sources in a precedence order](#listing-inactive-sources-in-a-precedence-order) for the others), each with the most specific level it has a rule at (unless that level is skipped, see [When records should follow the model's order for a while](#when-records-should-follow-the-models-order-for-a-while)), named after the call that sets it, `:record_attribute`, `:record`, `:model_attribute`, `:model` or `:global`, the precedence of its rule at that level, and the ruleset the rules at that level come from, `nil` for the base rules and for a record's own rules (see [Rulesets](#rulesets)). Without `attribute:`, it lists the order for every attribute, whose levels are `:record`, `:model` and `:global`. Precedences compare only within a level, so show each with its level, as "record attribute 1 · record 2", rather than ranking sources by the number.

  ```ruby
    foo.precedence_order(attribute: :height)
    # => [{ source: source2, level: :record_attribute, precedence: 1, ruleset: nil }, { source: source1, level: :record, precedence: 2, ruleset: nil }]
    foo.precedence_order                         # the order for every attribute of foo
    MyModel.precedence_order(attribute: :height) # the same, for records with no rules of their own
    MyModel.precedence_order

    foo.source_precedences     # => { 'height' => { source2 => 1 }, '' => { source1 => 2, source2 => 1 } }, '' standing for every attribute
    MyModel.source_precedences # => the model-wide rules, keyed the same way

    foo.update_precedence_order(nil, attribute: :height) # height back to foo's order for every attribute
  ```

`source_precedences` lists a record's own rules, and `LaForge::PrecedenceRule.for_records(MyModel)` the rules of a model's records that have rules of their own.

Each forge reads the global and model-wide rules. To read them once for a whole import run, wrap it in `LaForge.with_precedence_cache`. Rules and sources saved or destroyed inside the block take effect immediately; changes that skip callbacks, such as `update_columns` or `update_all`, and changes made by SQL or another process are seen once the block ends.

  ```ruby
    LaForge.with_precedence_cache do
      rows.each { |row| import(row) } # each import records entries and forges
    end
  ```

A controller action that updates a record can do the same, which helps when it forges more than once, as when it shows the `forge_diff` of an edit and then saves it with `forge!`.

  ```ruby
    class PlacesController < ApplicationController
      around_action(only: :update) { |_controller, action| LaForge.with_precedence_cache(&action) }
    end
  ```

A page that calls `precedence_order` for each of a record's fields can do the same, so the sources and rules are read once for the page rather than at each call.

Sources never tie in the global order, since a unique index keeps each source's own precedence unique. Two sources can share a precedence at a more specific level, such as two model-wide rules of 3 for the same attribute, and are then ranked by their own precedence. `LaForge::DataSource.by_precedence` lists sources highest first and `LaForge::DataSource.maximum_precedence` returns the highest.

#### Setting one source's precedence

To rank one source at a level without listing the others, set its precedence there directly. Its rule puts it above every source without one at that level, and the number only compares it with the other rules at the same level. Pass `nil` to remove it.

| Level | Set with |
|---|---|
| `:record_attribute` | `record.update_attribute_source_precedence(:height, source2, 3)`, or `precedence:` when recording |
| `:record` | `record.update_source_precedence(source2, 3)` |
| `:model_attribute` | `MyModel.update_attribute_source_precedence(:height, source2, 3)` |
| `:model` | `MyModel.update_source_precedence(source2, 3)` |
| `:global` | `source2.update!(precedence: 3)` or `LaForge.update_source_precedence(source2, 3)` |

A record's precedences are saved at once on a saved record, and with a new one otherwise, and take the expiry options its orders take. A precedence passed with `precedence:` when recording is kept when a value from the source is recorded for the attribute again without passing one, and removed by passing `precedence: nil`. A record's rules don't depend on the source's entries, so they can be set before the source has an entry, and survive the source's entries being destroyed.

  ```ruby
    foo = MyModel.new
    foo.record_data_entries({ height: 20, width: 5 }, source1)
    foo.record_data_entries({ height: 19 }, source2, precedence: 3) # Rank source2's height above source1 on this record
    foo.forge! # => Saves the model with the attributes { height: 19, width: 5 }

    foo.record_data_entries({ height: 18 }, source2)                  # Still precedence 3
    foo.record_data_entries({ height: 18 }, source2, precedence: nil) # Back to source2's own precedence
  ```

#### When records should follow the model's order for a while

To have records rank an attribute by the model-wide and global rules for a while, keeping the orders of their own for later, declare `skip_record_levels`. It is called with the record and the name the attribute's rules are stored under, as a String: the attribute's name, its attribute group's name for an attribute in a group, or a tracked association's name. Where it returns a truthy value, the record's own rules are skipped for that attribute, both its rules for the attribute and its rules for every attribute, so the model-wide and global rules decide. A precedence passed with `precedence:` when recording is a rule for the attribute, so it is skipped too. `nil` or `false` leaves the record's own rules applying. LaForge stores nothing for it, so answer from the application's own state.

Declare it as `ruleset_selector` is declared, as the name of a public method the model defines, called with the attribute's name, or a Proc given the record and the attribute's name. A model's own setting replaces the app-wide one, and `false` skips nothing on that model. A subclass keeps its parent's setting, and declaring another one on it raises, `false` included. A lambda that can't take both arguments raises where it's declared, and a method name raises the first time the model is ranked, or from `LaForge.verify_declarations!`, unless the model defines a public method by that name taking one argument, as a method answered through `method_missing` is not called.

  ```ruby
    LaForge.skip_record_levels = :follows_model_order?                                              # every laforged model
    class Place < ApplicationRecord
      laforged skip_record_levels: ->(place, attribute_name) { place.region == 'north' && attribute_name == 'name' } # this model only
    end
  ```

The record's rules stay stored, listed by `source_precedences` and `LaForge::PrecedenceRule.for_records`, and can still be set and removed, so once the setting no longer skips them they apply again at the next forge. `precedence_order(attribute:)`, `resolved_entry`, `resolved_source`, `resolved_entries`, `effective_precedence`, `LaForge::DataEntry.in_precedence_order` and `forge_diff` agree with the forge, so `precedence_order(attribute:)` lists a source with a rule of the record's own at the level of the rule that ranks it instead. `precedence_order` without `attribute:` names no one attribute, so it still lists the record's order for every attribute. A record's rules still expire while they are skipped, so an order that ends meanwhile doesn't come back.

A tracked association's members rank their own attributes by their own model's setting. Skipping the owner's record levels for the association doesn't skip the precedence a recording gave its members, unless the members' model skips them too.

LaForge asks each time it ranks a source for an attribute on a record that has a rule of its own for that attribute and source, and never caches the answer, so it can change between forges. A record with no such rule is never asked. A forge can ask more than once for one attribute, so keep the answer cheap. A forge ranks every attribute before it assigns any forged value, so a setting that reads the record's attributes sees them as the forge found them, as `forge_diff` does.

#### Rulesets

An advanced option, which an app with one source order everywhere doesn't need. When groups of records need their sources in different orders, such as places in different regions where a different directory is the authority, give each group a ruleset, which is a named copy of the model-wide and global rules. Sources, data entries and records' own rules are shared; only the orders differ.

A ruleset selector names each record's ruleset, as a method name or a Proc given the record. Its value is turned into a String, and `nil` or blank selects the base rules. A model's own selector replaces the app-wide one, and `false` keeps its records on the base rules.

  ```ruby
    LaForge.ruleset_selector = :region                                  # every laforged model
    class Place < ApplicationRecord
      laforged ruleset_selector: ->(place) { place.region }             # this model only
    end

    Place.update_precedence_order([business_registry], attribute: :name, ruleset: 'north')
    LaForge.update_precedence_order([cadastre, map_editor], ruleset: 'north')
    Place.update_attribute_source_precedence(:name, cadastre, 5, ruleset: 'north')
    LaForge.update_source_precedence(cadastre, 5, ruleset: 'north')     # one global rule in a ruleset; without ruleset:, the base rules

    place.precedence_order(attribute: :name)
    # => [{ source: business_registry, level: :model_attribute, ruleset: 'north' }, ...]
  ```

- **A record's own rules come first,** unless skipped (see [When records should follow the model's order for a while](#when-records-should-follow-the-models-order-for-a-while)). Below them, a record whose ruleset has rules ranks by that ruleset's attribute, model-wide and global rules; any other record ranks by the base rules. The two are never mixed. A ruleset is a complete set of orders, so a change to the base rules can't reach a ruleset's records in a way nobody chose there, and removing an order in a ruleset falls back to that ruleset's next less specific level.
- **The first rule written to a ruleset copies the base rules into it.** Every model-wide and global base rule is copied, in the same transaction as the rule being written, so the ruleset's records rank exactly as before except for that rule. From then on the ruleset keeps its own copy, and doesn't follow later changes to the base rules. `LaForge.fork_ruleset('north')` makes the copy without changing anything, and does nothing for a ruleset that has rules already.
- **`LaForge.reset_ruleset('north')`** deletes the ruleset's rules, so its records follow the base rules again. `LaForge.rulesets` lists the rulesets that have rules. Rulesets are created as they're used, and are named by Strings or Symbols of at most 100 characters. Names are case-sensitive, so `North` and `north` are two rulesets.
- **Only model-wide and global rules belong to a ruleset.** A record's own rules apply whatever its ruleset, unless skipped, so the record-level methods take no `ruleset:`.
- **Each ruleset is cached apart** inside `LaForge.with_precedence_cache`, and a copy or reset that rolls back is forgotten there too.

##### When the selector is called

The selector is called when a record is forged, by `forge`, `forge_attributes` or `forge_associations`, and by `forge_diff`, `precedence_order` and `member_sources`, never when the app boots. `member_sources` calls it for the owner and for the member it describes. `forge` and `forge_diff` call it once for each record, before any attribute is assigned, so a forge that changes what the selector reads ranks attributes and associations alike, and a `member_sources` call made during the forge, such as from a setter, ranks by that same selection. A forge forges a record's tracked associations before assigning its attributes, so a member whose selector reads its owner ranks by the owner as the forge found it, which is also what `forge_diff` previews. Other ranking helpers, such as `effective_precedence` and `DataEntry.in_precedence_order`, reuse the last selection until the record is forged again or reloaded.

##### Sources created or destroyed later

Every source keeps a global precedence in each ruleset, as in the base rules, so a source created later takes the precedence it is given in every ruleset in use, in the same transaction. The developer who adds a source decides its precedence in every ruleset, and changes it in one ruleset afterwards with `LaForge.update_source_precedence(..., ruleset:)`. Destroying a source deletes its rules in every ruleset.

  ```ruby
    LaForge.update_source_precedence(geocoder, -1, ruleset: 'north')        # ranked low in 'north'
    LaForge::DataSource.create!(key: 'business_registry', precedence: 0)    # ranks above geocoder in 'north' too
  ```

The precedence is copied as a number, and each ruleset keeps its own numbers, so the same precedence can rank a source differently there. `LaForge.update_precedence_order(..., ruleset:)` renumbers a ruleset's sources from their count down to 1, so a source created with precedence 40 after it ranks above every source in that ruleset, even where it ranks below them in the base rules. After adding a source, check its place in each ruleset, and move it there with `LaForge.update_source_precedence(..., ruleset:)`.

###### When the precedence is taken in a ruleset

Creating a source fails validation when another source holds its precedence in a ruleset, as it does when another source holds it in the base rules. The error names each ruleset and the source holding the precedence there, and suggests a precedence free everywhere. A source saved without validation raises `ArgumentError` with the same message, and nothing is saved. Pass a precedence that is free in every ruleset, or first move that source with `LaForge.update_source_precedence(..., ruleset:)` or reorder the ruleset with `LaForge.update_precedence_order(..., ruleset:)`.

##### Setting rulesets up while the app runs

Set rulesets up from one writer at a time. Two processes copying a ruleset at once don't copy it twice, since the unique indexes skip the rows the other inserted, but two processes making a ruleset's first write at the same moment can both copy the base rules, so a rule the first one removed can come back. Call `LaForge.fork_ruleset` once ahead of time, such as in a deploy task, to avoid it. Likewise, a ruleset change made while a source is created can take the source's precedence in that ruleset first, and the creation then fails and rolls back. Retry it with a free precedence.

### Querying
  ```ruby
    foo.data_sources # => The sources that provided at least one of foo's data entries, each listed once
    MyModel.joins(:data_sources).where(laforge_data_sources: { key: 'cadastre' }) # => Records with an entry from the cadastre

    MyModel.with_source(source1) # => All records with an entry from source1
    MyModel.without_source(source1) # => All records with no entry from source1

    MyModel.with_attribute(:height) # => All records with a recorded height attribute from any source
    MyModel.without_attribute(:height) # => All records with no recorded height attribute from any source

    MyModel.with_attribute_with_source(:height, source1) # => All records with a recorded height attribute from source1
    MyModel.with_attribute_with_source([:height, :width], source1) # => All records with a recorded height or width attribute from source1

    MyModel.with_attribute_without_source(:height, source1) # => All records with a recorded height from a source other than source1, whether or not source1 provides one too
    MyModel.with_attribute_without_source([:height, :width], source1) # => All records with a recorded height or width attribute from a source other than source1
    MyModel.with_attribute_with_source(:height, source1).with_attribute_with_source(:width, source1) # => All records with both a recorded height and width attribute from source1

    MyModel.without_attribute_with_source(:height, source1) # => All records with no recorded height attribute from source1, whether or not another source provides one
    MyModel.without_attribute_with_source([:height, :width], source1) # => All records with neither a recorded height nor a recorded width from source1
    MyModel.without_attribute_with_source(:height, source1).without_attribute_with_source(:width, source1) # => All records with neither a recorded height nor a recorded width from source1
  ```

Chained scopes all apply, and each record is returned once. The `without` scopes include records with no entries at all.

The same scopes are available on a record's entries and on `LaForge::DataEntry`.

  ```ruby
    foo.data_entries.with_source(source1).with_attribute(:height).exists?
    LaForge::DataEntry.with_source(source1).with_attribute(:height).where(record_type: 'MyModel').pluck(:record_id)
  ```

## Examples

These cover common ways of merging several feeds and manual edits into one record, and are covered by `spec/lib/usage_spec.rb`. They follow a map that places entities from several sources: a cadastre providing land records, a business directory that outranks it, a map editor whose edits outrank both, and a geocoder that only adds coordinates.

  ```ruby
    cadastre = LaForge::DataSource.create!(key: 'cadastre', precedence: 1)
    business_directory = LaForge::DataSource.create!(key: 'business_directory', precedence: 2)
    map_editor = LaForge::DataSource.create!(key: 'map_editor', precedence: 3)
    geocoder = LaForge::DataSource.create!(key: 'geocoder', precedence: 0)
  ```

### Importing

Each import run records everything the source currently says about a record, then forges. Attributes no source has an entry for are left as they are, so an importer can still write some columns directly.

  ```ruby
    place.record_data_entries({ land_use: 'Commercial', floor_area: 420 }, cadastre)
    place.notes = 'Entrance on 2nd Ave' # written directly, never recorded
    place.forge!
  ```

To see what an import would change before saving, use `forge_attributes` (the value every recorded attribute resolves to) or `forge_diff` (only those that differ from the record).

  ```ruby
    place.record_data_entries({ land_use: 'Mixed Use' }, cadastre)
    place.forge_diff # => { 'land_use' => ['Commercial', 'Mixed Use'] }
  ```

`forge_diff` compares each forged value, as it was recorded, with what the record reads.

#### When a writer changes what it is given

A model's writers often change the value they are assigned. A date column casts text to a date, a boolean column casts `'1'` to `true`, and a writer of the application's own may strip spaces, shorten a postcode or turn nil into a default. `forge_diff` then reports the attribute after every forge, although the next forge would leave it as it is, because the recorded value never equals what the record reads.

`through_setters: true` reports what the next forge would change. It takes the same options.

  ```ruby
    place.record_data_entries({ name: ' Harbor Building ', surveyed_on: '2024-05-01' }, cadastre)
    place.forge!

    place.forge_diff                        # => { 'name' => ['Harbor Building', ' Harbor Building '], 'surveyed_on' => [Wed, 01 May 2024, '2024-05-01'] }
    place.forge_diff(through_setters: true) # => {}
  ```

It assigns every forged value, in the order a forge assigns them, to an unsaved copy of the record, a `dup` marked read-only, and reads each attribute back from the copy. An attribute is reported when the copy reads differently from the record, with the value the copy reads. The copy is never validated or saved, and the record, its entries and its rules are left as they are. The assignment runs inside a transaction that is rolled back, which is a savepoint when a transaction is already open, so rows a writer creates, updates or destroys are restored.

A tracked association's membership is reported as it is without the option, and no association is assigned to the copy.

The writers do run, so the option is only as safe as they are:

- **Only the database is rolled back.** A job a writer enqueues outside the database, an HTTP call, an in-memory cache and class-level state are not undone. Neither is a write to another database.
- **Callbacks that run on save do not run.** A value that a `before_validation` or `before_save` callback would change is reported as the writer left it.
- **The copy has no id.** A writer that reads the record's id, or builds through an association that needs a saved owner, finds none.
- **A writer that saves or destroys the record raises.** The copy is read-only, so that writer's error is an `ActiveRecord::ReadOnlyRecord` saying so, raised with the others once the transaction is rolled back (see [When a writer refuses a value](#when-a-writer-refuses-a-value)).

#### When a writer refuses a value

A writer can raise for a value it does not take, as an enum does for a value outside it. A forge does not stop there. It assigns the remaining attributes, then raises one `LaForge::WriterError` naming every writer that raised, with the value it was assigned and the source the value came from.

  ```ruby
    place.record_data_entries({ land_use: 'Orbital', floor_area: 420 }, cadastre)
    place.forge!
    # => LaForge::WriterError: A writer of Place 7 raised while a forge assigned the forged values:
    #    Place#land_use= given "Orbital" from Cadastre raised ArgumentError ('Orbital' is not a valid land_use). ...
  ```

`forge!` saves nothing when it raises, and `forge_diff(through_setters: true)` raises the same error once its transaction is rolled back. The error gives each attribute's details, so an application can turn them into validation errors.

  ```ruby
    rescue LaForge::WriterError => error
      error.errors  # => { 'land_use' => #<ArgumentError: 'Orbital' is not a valid land_use> }
      error.values  # => { 'land_use' => 'Orbital' }
      error.sources # => { 'land_use' => cadastre }
  ```

Only a `StandardError` is collected. After `forge` raises, the record holds the values the other writers took, as it does after any forge that is not saved. A member's writer that raises while its owner is forged raises for the member, and stops the owner's forge.

Recorded attributes do not have to be columns. Any attribute with a setter can be recorded and forged, such as a `phone_number=` that maintains a phone number association. Values are stored as JSON, so record strings, numbers, booleans, dates, `nil`, or arrays and hashes of those; anything else, such as an object, raises `LaForge::InvalidValue` rather than coming back as something different.

### Editor overrides

An edit made in the map editor is recorded on the highest precedence source, so it outranks every importer and survives their later runs. Pass `attributes:` to forge only the edited attribute.

  ```ruby
    place.record_data_entry(:name, 'Harbor Building', map_editor)
    place.forge!(attributes: :name)

    place.record_data_entries({ name: 'Harbour Bldg' }, business_directory) # a later import run
    place.forge! # => name stays 'Harbor Building'
  ```

A value that was applied some other way, such as an approved suggested edit, can be recorded and saved without forging. The record is left as it is, and the entry takes part in every later forge.

  ```ruby
    place.record_data_entries({ name: place.name }, map_editor)
    place.save!
  ```

### Falling back to the next source

To drop an override so the next source's value takes over, remove its entries.

  ```ruby
    place.forge!(attributes: :name) { place.remove_data_entries(attribute_names: :name, sources: map_editor) }
    # => name is the business directory's latest value
  ```

Destroying the entries, as `place.data_entries.with_source(map_editor).with_attribute(:name).destroy_all`, has the same effect from the next forge.

Entries keep being applied at every forge until they are deleted. To make a value written directly to a column stick, or to let an attribute resolve to a lower source's value, delete the outranking entries.

  ```ruby
    LaForge::DataEntry.with_source(business_directory).where(record_type: 'Place', record_id: place_ids, attribute_name: 'name').delete_all
  ```

### Per-entry precedence

A source's value for an attribute of one record can outrank sources with a higher precedence. Pass `precedence:` when recording it, and the precedence is kept for that attribute and record, as described in [Precedence](#precedence). A rule puts its source above every source without a rule at that level, so the number only matters against other rules at the same level.

  ```ruby
    place.record_data_entries({ land_use: 'Commercial' }, cadastre, precedence: 100) # outranks the map editor's land use on this place
    place.forge!
  ```

To keep the map editor on top while the cadastre outranks the other importers on this place, set the place's order for the attribute, including both.

  ```ruby
    place.update_precedence_order([map_editor, cadastre], attribute: :land_use)
    place.save!
  ```

### When a source stops providing a record

To blank what the source provided, record `nil` for it. Attributes a higher source provides are unaffected.

  ```ruby
    place.record_data_entries({ name: nil, phone_number: nil }, business_directory)
    place.forge!
  ```

To stop applying what the source provided instead, remove its entries. Each attribute falls back to the next source, or keeps its value where no other source has one.

  ```ruby
    place.forge! { place.remove_data_entries(attribute_names: %i[name phone_number], sources: business_directory) }
  ```

To stop applying what the source provided and keep it readable, expire its entries. Forging leaves them out as it leaves out any expired entry (see [Expiring a change](#expiring-a-change)), and recording from the source again clears the expiry. An entry that has already expired keeps its time, so an import can expire the records missing from every run. The record's save writes the expiry, so expiring, forging and saving take one save.

  ```ruby
    place.forge! { place.expire_data_entries(business_directory) }                                       # everything the source has on the place, as of now
    place.forge! { place.expire_data_entries(business_directory, attributes: %i[name phone_number]) }    # only these, and the rest of their groups
  ```

To save an explicit value instead, such as for a column that cannot be blank, remove the entries outside `forge!` and save the value. The entries are deleted on save without the attribute being forged.

  ```ruby
    place.remove_data_entries(attribute_names: :listed, sources: business_directory)
    place.update!(listed: false)
  ```

Whether another source still has entries on the record tells whether anything else still claims it exists. A source that only provides values, such as the geocoder, can be left out of that check. For a member of a tracked association, also check the sources that list it (see [Inspecting associations](#inspecting-associations)).

  ```ruby
    place.data_entries.with_source(business_directory).destroy_all
    place.archive! if place.data_entries.without_source([business_directory, geocoder]).empty?
  ```

When the source's entries were expired rather than destroyed, they are still there, so ask for the unexpired ones, once the record is saved.

  ```ruby
    place.data_entries.without_source([business_directory, geocoder]).unexpired.exists?
  ```

#### When the expired source listed members

Expiring a member list removes no member. A member only that member list included becomes a row no member list names, which forging leaves alone, and recording the source's member list again leaves it too (see [Expiring a member list](#expiring-a-member-list)). The source's entries on each member its member list names are expired too, down every level, and a forge of the place before its save forges those members, so a member another source lists falls back to that source's values at the same forge. Recording the source's member list again clears the expiry of each entry on a member that the recording writes. So expire a source only from the importer that records from it. Another caller recording from the source, such as on a member directly, clears the expiry each time, and the member's values switch back and forth between runs. To remove the members the source alone listed, withdraw it instead (see [When a source stops listing members](#when-a-source-stops-listing-members)).

A new member that a forge built from the expired member list, and the owner has not saved, is not a row yet. The next forge finds no member list including it and drops it, so the owner's save does not create it. Saved before that forge, it is created with the source's entries on it expired.

The owner's forge finds those members by the unsaved changes to their entries' expiries:

- **Each forge before the save forges them again**, since their expiries are still unsaved.
- **Once the place is saved or reloaded**, each member takes the expiry at its own next forge, as any expired entry does. `LaForge::DataEntry.expiring(before:)` finds them.
- **A loaded member with an entry that newly counts as expired is forged with its owner**, whoever expired it, and so is each member between it and the owner. A member whose entry has an expiry that has not passed, or one a recording cleared, is not.
- **An expiry on a source that fires while recording on a loaded member directly** counts too, so the owner's forge forges that member and applies the recording's other values with it.

`member_sources` leaves the expired member list out, as forging does, so `listed_by` no longer names its source. `source_values` returns what each source said, expired or not, so it still returns the members of the expired member list, for matching a returning source's rows to the members it listed before.

##### When the source's member list left a member out just before the expiry

A member the source's last member list left out before the expiry is removed at the save when a forge ran between that recording and the expiry, since that forge acted on the withdrawal. When none did, the member stays. Recording the source's member list again replaces the expired one without withdrawing the member, so it stays then too, and `unlisted_members` returns it.

### Inspecting where values came from

  ```ruby
    place.data_source_keys                               # => ['cadastre', 'business_directory']
    place.data_source_keys(attributes: :parcel_number)   # => ['cadastre']
    place.data_source?(map_editor)                       # => false

    # The entry forging takes for an attribute, its resolved entry, and its source
    place.resolved_entry(:name)                          # => #<LaForge::DataEntry attribute_name: "name", value: "Harbor Building", ...>
    place.resolved_source(:name)                         # => business_directory
    place.resolved_entries                               # => { 'name' => #<LaForge::DataEntry ...>, 'parcel_number' => ... }

    # An attribute's entries, resolved entry first
    LaForge::DataEntry.in_precedence_order(place.data_entries.select { |entry| entry.attribute_name == 'name' }, record: place)

    # The sources in the order they rank for an attribute, and the level and precedence that rank each
    place.precedence_order(attribute: :name)

    # What would be forged without a source, such as the import value an edit replaced
    place.forge_attributes(attributes: :name, except_sources: map_editor)
  ```

`resolved_entries`, `resolved_entry` and `resolved_source` rank as `forge` does, by the record's ruleset and its unsaved entries and rules, leaving out inactive sources and expired entries. They return `nil` for an attribute no source provides. `resolved_entries` covers every attribute a source provides, leaving out tracked associations, or the attributes passed as `attributes:`.

`effective_precedence` on an entry is the precedence of its most specific rule. Since sources rank by level first, compare entries with `in_precedence_order` rather than by that number, and show a source's precedence with its level, as `precedence_order` gives them.

A source that lists a member of a tracked association without saying anything about it has no entries on the member, so it isn't among the member's sources; `member_sources` on the owner names it (see [Inspecting associations](#inspecting-associations)).

### Fields that come from one source together

Some attributes only make sense from one source together, such as the lines of an address, since one source's street with another's postcode is a broken address. Declare them as an attribute group.

  ```ruby
    class Place < ApplicationRecord
      laforged attribute_groups: { postal_address: %i[street postcode city] }
    end
  ```

- **Forging** takes every attribute of the group from the source whose entry for any of them ranks highest. An attribute that source has no entry for is `nil` rather than falling back to another source's value.
- **Recording** some of a group's attributes but not all of them raises, naming the missing ones, in every mode and for members recorded through an owner. Pass `nil` for a value the source doesn't have.
- **Precedence** is set on the group, as `place.update_precedence_order([...], attribute: :postal_address)`, and a record's or model's order for every attribute ranks the group as a whole. A rule on one of its attributes raises, naming the group. `precedence:` given while recording goes to the group.
- **Inspecting** an attribute of a group with `resolved_source(:street)` returns the source that decided the group, and `resolved_entry(:street)` returns that source's entry for `street`, which is `nil` when it has none.
- **Removing and forging** one attribute of a group, with `remove_data_entries(attribute_names:)` or `forge_attributes(attributes:)`, covers the whole group.

### Deactivating a source

A source that is no longer used can be deactivated. From each record's next forge, its entries are left out as if it had none, so attributes fall back to the next source, or keep their value where no other source has one. Nothing changes until a record is forged, and its entries are kept. Recording still works, and activating it again restores what it says at the next forge.

  ```ruby
    geocoder.update!(active: false)
    place.forge! # coordinates fall back to the next source, or stay as they are
  ```

In a tracked association, an inactive source's member lists are left out too. Members only it listed become rows no member list has named, which are left alone, and its exclusions and tombstones stop applying until it is active again. A tenant it excluded that another source listed as new meanwhile is removed, per `dependent:`, by the first forge after it is activated again. A tenant the application created itself meanwhile, after `LaForge.resolved_tombstone` returned nil for it, keeps its id and is not matched against the tombstone, so the exclusion does not apply to it.

#### Listing inactive sources in a precedence order

An inactive source keeps its precedence rules, so a settings screen can still show it and let it be reordered for when it is active again. `precedence_order` leaves it out unless given `include_inactive: true`, which lists every inactive source where it would rank if active, with the level and precedence of its own rules. Tell them apart by `source.active`. Forging still leaves them out.

  ```ruby
    Place.update_precedence_order([geocoder], attribute: :coordinates)
    geocoder.update!(active: false)
    place.precedence_order(attribute: :coordinates, include_inactive: true)
    # => [{ source: geocoder, level: :model_attribute, precedence: 1, ruleset: nil }, { source: map_editor, level: :global, precedence: 3, ruleset: nil }, ...]
    Place.precedence_order(attribute: :coordinates, include_inactive: true) # the same, for places with no rules of their own
  ```

### Expiring a change

A change to one record can be made to expire, so the record goes back to what its sources say without it and no one has to remember to undo it. A recorded value, a record's precedence order, a single precedence, or several of them in one save, take `expires_at:` (a time) or `expires_on:` (a source). An expiry on a source holds the change until the source provides a different value, as when an editor corrects a value until the source fixes it, or with `expires_when: :matches`, until the source agrees with it (see [Expiring when a source agrees](#expiring-when-a-source-agrees)). It fires at the first value recorded from that source that differs from the source's own entry for the attribute, and sets `expires_at` to when that value was recorded. Recording the same value from the source again, as an import does each time it runs, leaves the change in place.

  ```ruby
    # Rename the place until the cadastre's name for it changes
    place.record_data_entries({ name: 'Harbor Building (temporary)' }, map_editor, expires_on: cadastre)

    # Rank the business registry first for the name for a month
    place.update_precedence_order([business_registry], attribute: :name, expires_at: 1.month.from_now)
    place.forge!
  ```

- **Recording the value again, or setting the order again, replaces its expiry**; leaving the options out clears it. A precedence passed with `precedence:` while recording takes the same expiry.
- **An expiry on a source applies to values. Membership expires only at a time.** A member list, and a member's inclusion or exclusion in an edit, take `expires_at:` and leave out `expires_on:` and `expires_when:`. The values recorded with them take all three (see [Expiring a member list](#expiring-a-member-list)).
- **An expired row is left out of forging, and kept.** Like an inactive source's entries, an expired value no longer counts, so the attribute falls back to the next source, or keeps its value where no other source has one; an expired order no longer ranks, so the order at the next less specific level applies. The rows stay readable, so a settings screen can show when a change expired, and removing them is up to the application. `source_precedences` lists only the rules that still count.
- **An expiry on part of an attribute group applies to the whole group.**
- **Only changes to one record expire.** Model-wide and global rules are configuration; giving one an expiry raises.

**Timing is the application's job.** Like any precedence change, an expiry takes effect at the record's next forge; nothing changes in between. An expiry on a source takes effect at the forge that follows the recording from that source, which an import does anyway. For expiries at a time, list what expires and forge those records on schedule, or warn ahead of time.

  ```ruby
    LaForge::DataEntry.expiring(before: 1.week.from_now)       # expired already, or expiring within the week
    LaForge::PrecedenceRule.expiring(before: Time.current)     # rules that have expired, whose records need a forge
    LaForge::DataEntry.expired                                 # and .unexpired; both take a time, now by default
  ```

LaForge publishes nothing when a change expires by time, and the forge writes nothing because of an expiry, since an expiry is not new data. The event that recorded the change carries its expiry, so the application's change tracking can note when it will expire and decide what to do (see [Following changes](#following-changes)). An expiry on a source that fires sets `expires_at` on the waiting entry, which is published when the entry is saved.

#### Which values end an expiry on a source

With the default `expires_when: :changes`, a value from the source ends the expiry when it differs from the source's own entry for the attribute, not from the record's forged value, so a source that comes to provide the editor's value ends it too. For an attribute group, a different value for any of the group's attributes ends it, and for a record's order or precedence for every attribute, a different value for any of the record's attributes or tracked associations. For a precedence on a tracked association, a member list ends it when it covers some member differently from the source's previous member list. What a member list says about a member besides its key counts on the member's own entries once a forge records it there. A member the source lists again after a forge removed it is the same member when the tombstone matcher recognizes it. A source that had no entry for the attribute ends the expiry with its first value. A source with no member list covers no member, so its first member list ends an expiry only when it covers some member.

An attribute's values are compared as an entry's value reads once saved and loaded again, so `:open` and `'open'` are the same value (see [Matching values](#matching-values)).

Only a value recorded after the change counts, so a member list recorded from the source earlier, kept pending on an owner until the owner is forged, does not end it. A value can't expire on the source it comes from, since the next recording from that source replaces it anyway.

A change kept pending on an owner is made when its member list was recorded, so a recording from the source made after that and before the owner is forged ends it, whether that is a later member list forged with it or a recording on the member itself, with the limits in [Recordings on a member before its owner is forged](#recordings-on-a-member-before-its-owner-is-forged). If the source is deleted before the owner is forged, the change keeps only its expiry at a time, when it has one.

#### Expiring when a source agrees

Some changes should hold until the source agrees with them, rather than until the source provides something else, such as a place's name fixed in the map editor that should stay until the cadastre provides the same name. `expires_when: :matches`, given with `expires_on:`, ends the change when its value matches the value of the `expires_on:` source. `expires_when: :changes`, the default, is the expiry described above.

  ```ruby
    place.record_data_entry(:name, 'Harbor Building', map_editor, expires_on: cadastre, expires_when: :matches)
  ```

| `expires_when:` | The change ends when | Compares |
|---|---|---|
| `:changes` (the default) | a value recorded from the source differs from the source's entry | the source's new value with its previous one |
| `:matches` | the change's value matches the source's value | the change's value with the source's |
| `:records` | any value is recorded from the source (see [Expiring on any value from a source](#expiring-on-any-value-from-a-source)) | nothing |

- **It is checked as a state**, each time a value from the source is recorded, the same value included, and when the change is recorded. A change that already matches expires as it is recorded, at its own `recorded_at`, and the row is kept, so a settings screen can show why.
- **Values are compared by match value** (see [Matching values](#matching-values)).
- **A source with no entry provides no value**, so nothing matches it, and neither does a source whose entry has expired. A `:changes` expiry still ends with a source's first value.
- **A time limit comes from passing `expires_at:` as well.** Whichever comes first ends the change.
- **Attribute groups match when every attribute of the group matches.** Attributes recorded together are compared once they are all recorded.
- **`LaForge.with_settings`, `update_precedence_order`, `update_attribute_source_precedence` and `update_source_precedence` take `expires_when:` too**, and the `expires_when` of an entry is in the event it publishes (see [Following changes](#following-changes)). `expires_when:` without `expires_on:` raises.

##### Expiring a precedence on a match

A precedence rule has no value of its own, so it compares its source's entry for the same record and attribute. Recording a rule whose source has no entry there raises, naming the attribute and the source, and so does a rule for the `expires_on:` source itself, which would only compare its entry with itself. In a precedence order, each source's rule ends on its own.

  ```ruby
    # Rank the map editor first for the name until the cadastre provides the map editor's name
    place.update_precedence_order([map_editor], attribute: :name, expires_on: cadastre, expires_when: :matches)
  ```

A record's order or precedence for every attribute has no one value to compare, so it raises for `expires_when: :matches`. Set the order with `attribute:`, or the precedence with `update_attribute_source_precedence`, for each attribute that should end on a match, or expire the rule for every attribute with `:changes` or `:records`.

##### Expiring a correction and its precedence together

A correction that should hold until the source agrees with it, and outrank that source on this record until then, takes two changes with the same expiry: the corrected value, and an order that lists only the correcting source.

  ```ruby
    # Keep the map editor's name, ranked above the cadastre's, until the cadastre provides the same name
    place.record_data_entry(:name, 'Harbor Building', map_editor, expires_on: cadastre, expires_when: :matches)
    place.update_precedence_order([map_editor], attribute: :name, expires_on: cadastre, expires_when: :matches)
  ```

- **The order lists only the correcting source.** Sources not listed rank below it, in the order of the next less specific level, so `[map_editor]` ranks the same as an order listing the map editor first and every other source after it in that order.
- **The `expires_on:` source is not listed.** Each rule in an order compares its own source's entry with the `expires_on:` source's, so a rule for the cadastre would compare its entry with itself, and a rule for a source with no entry on the record has nothing to compare. Both raise.
- **Both end together.** The entry and the rule both compare the map editor's name with the cadastre's, so the cadastre value that matches ends both.
- **The entry doesn't need the rule.** It expires when the cadastre agrees, wherever the map editor ranks, so where the map editor already outranks the cadastre, record the value alone.

##### Tracked associations

A precedence on a tracked association has no value to compare, so it raises for `expires_when: :matches`, naming the association, whether it is set with `update_precedence_order` or passed with `precedence:` while recording a member list. A member list, an edit and a wrapped member take `:matches` for the values they record, since membership expires only at a time. Each value is recorded on its member when the owner is forged, and compares with what the source has provided by then.

#### Expiring on any value from a source

Some changes should hold only until the source next provides the attribute, whatever it provides, such as a phone number fixed in the map editor that should stay until the next import from the cadastre. `expires_when: :records`, given with `expires_on:`, ends the change the next time a value is recorded from the `expires_on:` source.

  ```ruby
    place.record_data_entry(:phone_number, '555-0100', map_editor, expires_on: cadastre, expires_when: :records)
  ```

- **Any value counts**, whether it is the same as the source's entry, different, or matches the change, and so does the source's first entry for the attribute.
- **Only a value recorded after the change counts**, as with `:changes`, so a member list recorded from the source earlier, kept pending on an owner until the owner is forged, does not end it.
- **An attribute group ends with a recording of the group.** A precedence rule ends with a recording of its attribute or group from its `expires_on:` source, and a record's rule for every attribute with a recording of any of the record's attributes or tracked associations.
- **A precedence on a tracked association ends with a member list recorded again from the source**, whatever it covers.
- **A change kept pending on an owner** may not end on a recording made on the member before the owner is forged (see [Recordings on a member before its owner is forged](#recordings-on-a-member-before-its-owner-is-forged)).

#### Matching values

Two values of an attribute match when they read the same once saved and loaded again, so a value recorded for the first time compares as it will after a round trip, and `nil` matches only `nil`. A model can give an attribute its own match value with `match_by:`, a proc that takes one value in that stored form and returns what to compare. Two values match when their match values are equal.

  ```ruby
    class Place < ApplicationRecord
      laforged match_by: { name: ->(value) { value&.strip&.downcase } }
    end

    LaForge::ValueMatcher.for(place, :name).matches?('Harbor Building', 'harbor building ')  # => true
    LaForge::ValueMatcher.for(Place, :name).match_value('Harbor Building')                   # => "harbor building"
  ```

- **`match_by:` never changes what is recorded or forged.** It only decides whether two values are the same, so the cadastre going from `'Harbor Building'` to `'harbor building '` ends no expiry on it, and both triggers compare the same way.
- **`nil` reaches the proc**, which decides how `nil` matches, so write it to accept `nil`.
- **An application can use the same matcher**, as a screen can to disable `:matches` when the change's value already matches the source's. `ValueMatcher.for` takes a record, a model, or anything else that names the model, such as its name or a data entry. `matches?` compares two values and nothing else, so a source with no entry has to be checked for first.
- **`match_by:` covers one attribute.** Declaring it raises for a tracked association, whose members are identified by `key:` and `tombstone_matcher:`, and for an attribute group, which is declared on each of the group's attributes. A `belongs_to` is declared on its foreign key.
- **Declaring `match_by:` never touches the database**, so an app can boot without one, as for an asset precompile. An attribute the model doesn't have raises at the model's first matcher instead, from `ValueMatcher.for` or from a recording that compares values.

#### Expiring a member list

An expired member list stops counting, exactly as an inactive source's member list, and nothing is removed because of the expiry itself. A member list recorded whole, as a complete or partial list, expires as a whole at the call's `expires_at:`. A member only it included becomes a row no member list names, which forging leaves alone. A member another member list excludes, such as a complete list from a lower precedence source that leaves it out, is removed by the next forge, since the expired member list no longer includes it. An expired exclusion or tombstone no longer stops lower precedence sources from adding the member back. What the member list says about members is recorded on them with the call's expiry, `expires_on:` included, so their attributes fall back at its time, or on the source's recordings.

The next recording from the source replaces the expired member list, whether it is a complete list, a partial list or an edit, and reads nothing from it. So it withdraws no member the expired member list included, and an edit starts a new partial list. A member only the expired member list included stays until the application removes it, and `unlisted_members` finds it (see [Inspecting associations](#inspecting-associations)).

#### Expiring one member

In an edit (`mode: :edit`), `expires_at:` is given to each member the edit includes or excludes, not to the source's member list, so editing one member leaves the expiries earlier edits gave the others as they are. Editing the same member again replaces its expiry, and leaving the options out makes it permanent. The values an edit passes with a member take the edit's expiry, so they expire with the source's inclusion of the member, and with `expires_on:` also when that source provides another value, while the inclusion stays. The source's other entries on the member, recorded without that expiry, keep counting. To stop using what a source provides for chosen members now, entries included, call `expire_members` (see [When a source stops providing some members](#when-a-source-stops-providing-some-members)).

  ```ruby
    # Close the corner café until March; a later edit of another tenant leaves that alone
    place.record_data_entries({ tenants: { exclude: [corner_cafe] } }, map_editor, mode: :edit, expires_at: Date.new(2026, 3, 1).beginning_of_day)
    place.record_data_entries({ tenants: [{ id: harbor_books.id, unit: '2B' }] }, map_editor, mode: :edit)
  ```

- **A partial list no longer covers a member whose inclusion or exclusion has expired**, as an expired member list covers none. A partial list the source records next doesn't withdraw a member whose inclusion has expired, as it doesn't after an expired member list, so the source's entries on the member that were recorded without that expiry keep counting. `expire_members` expires both. Once an inclusion expires, a forge removes the member when a complete list from another source leaves it out, and once an exclusion or its tombstone expires, it no longer stops lower precedence sources from adding the member back. A complete list's own inclusion that has expired excludes the member, as the list no longer lists it, and so does the source's next complete list that leaves the member out. What an expired inclusion said about the member is not recorded on it.
- **A complete list can't exclude a member with `expires_at:`.** Excluding from it drops the member from the list. Record the source's list with `mode: :partial`, or exclude from another source.
- **Edits don't change the member list's own expiry.** A member list recorded whole with an expiry expires as a whole, edits since included. An edit over a member list whose expiry has passed starts a new member list, which does not expire. A `precedence:` passed with an edit takes its expiry, `expires_on:` included, as it does when recording an attribute.
- **The `expiring` scopes can't see these expiries**, which are kept in the member list's value. `place.data_entries.membership_expiries(:tenants)` lists them, as `[{ source_id:, key:, expires_at: }]`.

#### Settings for part of a payload

`LaForge.with_settings(value, precedence:, expires_at:, expires_on:, expires_when:)` wraps any part of a payload with settings of its own, which replace the call's for everything recorded from it: an attribute's value, a belongs_to, a member (its attributes, nested lists and its inclusion), an exclusion, or a nested list. Options left out are not given, so a wrapper without an expiry makes what it wraps permanent. An expiry on a source in a wrapper goes to the values recorded from what it wraps, and not to an inclusion, an exclusion or a member list, which take only `expires_at:`. One call then records what would otherwise take one call per setting.

  ```ruby
    place.record_data_entries({
      name: LaForge.with_settings('Harbor Building (temporary)', expires_on: cadastre),
      tenants: {
        include: [{ id: harbor_books.id, unit: '2B' }, LaForge.with_settings({ name: 'Bakery Pop-up' }, expires_at: 1.month.from_now)],
        exclude: [LaForge.with_settings(corner_cafe, expires_at: 3.months.from_now)]
      }
    }, map_editor, mode: :edit)
  ```

- **Precedence ranks a source for a whole association**, so a wrapper's precedence on a member applies to the member's own attributes, and the association's precedence comes from the call, or from a wrapper around the association's whole value. A wrapper with a precedence of its own around a member with no attributes, such as an exclusion or a saved record, raises.
- **An attribute group takes one set of settings.** Wrapping some of its attributes but not the others, or wrapping them differently, raises.
- **Settings go where something can carry them.** Wrapping part of an attribute's value, part of a member's key, a list of members rather than each member, or a member to forget raises, saying where, in nested lists too, before anything is saved. `record_data_entry` takes a wrapped value too.

#### Recordings on a member before its owner is forged

A change kept pending on an owner reaches its member at the owner's forge, and is judged then from the member's current entries, which show only the source's latest recording. So a recording from the `expires_on:` source made on the member in between can end the change too early, too late or not at all.

- **Too early.** A `:changes` expiry ends on any recording that moved the entry's `recorded_at`, even one a direct recording would ignore. That is a value with the same match value, or the same value with a new expiry. The forge doesn't compare the values.
- **Too late.** With several recordings in between, `expires_at` is the time of the latest one rather than the first that counts. A source that changes its value and changes it back ends the change when it changed back.
- **Not at all.** An identical recording leaves the entry as it was, so it doesn't end a `:records` expiry.

Forging the owner right after recording its member lists closes the window, since a recording on the member then finds the change there and judges it as usual. `forge!(attributes:)` doesn't count, as it leaves the pending items in place. Nothing on a row shows that this happened to it. Its `created_at`, `recorded_at` and `expires_at` look the same whether the expiry was judged correctly or not.

### Following changes

Each data entry saved new, or with its value or its expiry changed, and each one destroyed, publishes `LaForge::DataEntry::CHANGED` (`'data_entry_changed.laforge'`), so an application can follow what sources say without reading every entry, such as to notice that an import changed the value an editor's entry replaced.

  ```ruby
    ActiveSupport::Notifications.subscribe(LaForge::DataEntry::CHANGED) do |*, payload|
      payload # => { entry:, record_type:, record_id:, attribute_name:, source_id:, value_was:, value:, destroyed:, expires_at:, expires_on_source_id:, expires_when: }
    end
  ```

The event fires once the write is committed, and not at all if the transaction rolls back, so a subscriber can enqueue a job, notify someone, or update another store without acting on a change that never happened. A write outside an explicit transaction is committed, and published, as it is saved. Each payload is taken when its write is made, so `value_was` and the expiry are right when one transaction saves an entry more than once.

The payload carries the entry's expiry, so recording the same value again with a new or cleared expiry publishes too. Nothing is published when a change expires by time; the event that recorded it already said when it would (see [Expiring a change](#expiring-a-change)).

Writes that skip callbacks publish nothing. These are `LaForge.merge` moving entries between records, and rows removed by database cascades, such as when a source is deleted.

Each precedence rule created, changed in its precedence or expiry, or destroyed publishes `LaForge::PrecedenceRule::CHANGED` (`'precedence_rule_changed.laforge'`) the same way, once the write commits. An expiry on a source that fires publishes its `expires_at`, so an application can end a related rule at the same time, such as the owner's order for one member when the member's own order expires.

  ```ruby
    ActiveSupport::Notifications.subscribe(LaForge::PrecedenceRule::CHANGED) do |*, payload|
      payload # => { rule:, record_type:, record_id:, attribute_name:, member_key:, source_id:, ruleset:, level:, precedence_was:, precedence:, destroyed:, expires_at:, expires_on_source_id:, expires_when: }
      next unless payload[:record_type] == 'Tenant' && payload[:expires_at] && !payload[:destroyed]

      tenant = Tenant.find(payload[:record_id])
      place = tenant.occupiable
      place.update_precedence_order([cadastre], attribute: :tenants, member: tenant, expires_at: payload[:expires_at])
      place.save!
    end
  ```

`member_key` is the member's key hash for an order on one member, and nil otherwise. `ruleset` is nil for the base rules, and `level` is one of `LaForge::PrecedenceRule::LEVELS`. Rules written without callbacks publish nothing: those `LaForge.merge` moves, those `LaForge.fork_ruleset` copies and `LaForge.reset_ruleset` deletes, and those deleted with their record or source. Renaming an order for one member, when its member gets a tombstone or a new id, publishes nothing either.

### Counting across records

Counts across many records, such as how many places have an order of their own for the name, counting their orders for every attribute, are queries on LaForge's tables, such as `LaForge::PrecedenceRule.for_records(Place).where(attribute_name: ['name', LaForge::PrecedenceRule::ANY_ATTRIBUTE]).distinct.count(:record_id)` or `LaForge::DataEntry.with_source(map_editor).with_attribute(:name).where(record_type: 'Place').count`. The default index on `laforge_data_entries` starts with the record, so for counts by attribute and source on a large table, add one.

  ```ruby
    add_index :laforge_data_entries, %i[record_type attribute_name source_id], name: :index_laforge_data_entries_on_type_attribute_and_source
  ```

It costs every write, so add it only where those counts are needed.

### Merging duplicate records

When two records turn out to be the same, merge what LaForge holds for the duplicate into the survivor, then forge the survivor.

  ```ruby
    result = LaForge.merge(survivor, duplicate)          # on a conflict, the duplicate's entry is kept, as the argument's is in Hash#merge
    result = LaForge.reverse_merge(survivor, duplicate)  # on a conflict, the survivor's entry is kept
    survivor.forge!
    duplicate.archive!                                   # the duplicate is left to the application
  ```

- **Attribute entries and per-record precedence rules** move to the survivor. Where both records have one for the same attribute and source, that's a conflict, and the function decides which is kept, unless only one of them has expired, in which case the one that still counts is kept. The other is destroyed.
- **Members of tracked associations** move to the survivor with their ids and everything recorded on them. Where both records have a member with the same key, as two join rows naming the same category do, the survivor's row is kept, and the duplicate's row is merged into it the same way, forged, and destroyed. Where both have a has_one member with different keys, such as markers with different labels, the merge raises `ArgumentError` before anything moves, since the survivor can hold only one. Remove one of them, or give them the same key, then merge again. The same goes for one source's has_one lists on both records that name members with different keys, as before either record is forged.
- **Each source's member lists** on the two records are combined, so the survivor's list names every member either named, and keeps both records' tombstones. Where the lists cover a member differently, the preferred member list's coverage of it is kept, which is the duplicate's for `merge` and the survivor's for `reverse_merge`.
- **A duplicate's expired member list** adds nothing to the survivor's member list from the same source, so a member only that expired member list included is a row no member list names on the survivor.
- **Not touched:** associations LaForge doesn't track, and the duplicate itself, which is left with no LaForge data for the application to archive or destroy.

The result says what moved and what conflicted, as `{ entries_moved:, entries_conflicting: [{ attribute:, source:, kept: }], precedence_rules_moved:, precedence_rules_conflicting: [{ attribute:, member_key:, source:, kept: }], members_moved: { 'tenants' => [ids] }, members_merged: { 'place_categories' => [{ kept:, removed: }] } }`, where a conflict between both records' orders for every attribute has `attribute: ''`, and `member_key:` is the member's key hash for a conflict between both records' orders for one member (see [When one member needs its own order](#when-one-member-needs-its-own-order)), or nil. An order for one member moves to the survivor with its member key, which a merged member keeps, since members are merged only when their keys are equal. Both records must be saved, of the same model, and have no unsaved entries or rules. The merge runs in a transaction and is saved immediately.

### Pitfalls

- Recorded entries are unsaved until the record is saved. Reloading the record before saving discards them, along with any forged values.
- `forge` applies every stored entry, so stopping recording an attribute is not enough to stop forging it; its existing entries must be deleted.

## Associations (experimental)

LaForge can track associations alongside attributes. The API is experimental and may change.

Recording never touches an association. Each source's member list is stored as a data entry on the owner, and only `forge` resolves the member lists into the association's membership and assigns it, as assigning the collection yourself would.

### belongs_to

A `belongs_to` association needs no declaration. Record the associated record, or `nil`, and it is stored as the foreign key (and the type, when polymorphic), resolved across sources like any attribute. The associated record must already be saved.

  ```ruby
    tenant.record_data_entries({ occupiable: place }, business_directory) # stored as occupiable_id and occupiable_type
  ```

### Declaring has_many and has_one associations

Tracking a `has_many` or `has_one` association is about which members (Rails' associated records) belong to it, its membership. Every member is identified by a key:

- The rows of a join model, such as those behind a `has_many :through`, are identified by the records they reference. LaForge derives that key from the association's reflection. It is every `belongs_to` on the member other than the one pointing back at the owner, with its type column for a polymorphic one.
- Other records, such as tenants, are identified by their primary key. A source names an existing member by its `id`, and a new member by its attributes alone (see [Naming members](#naming-members)).
- `key:` names other columns instead, for a natural key such as a weekday, or an identifier every source shares. It also overrides a derived key, as `key: :id` does for an owned model that happens to belong to another record.
- A `has_one` with no key has a single member, which every source lists.
- Member order is written to the integer column the association's scope orders by, such as `position` for `-> { order(:position) }`, in the scope's direction, unless that column identifies the member or its owner. `order_column:` names the column instead, written ascending, which a scope ordering by an expression such as `Arel.sql(...)` needs, and `order_column: false` writes no order. The list's order replaces a position recorded on the member itself.
- `tombstone_matcher:` recognizes a member a source excluded when a source lists it again (see [Removed members that sources list again](#removed-members-that-sources-list-again)).

  ```ruby
    class Place < ApplicationRecord
      has_many :place_categories, -> { order(:position) }, dependent: :destroy
      has_many :categories, through: :place_categories
      has_many :parcel_links
      has_many :tenants, as: :occupiable, dependent: :destroy
      has_one :marker, as: :markable, dependent: :destroy

      laforged associations: [
        :place_categories, # identified by category_id; ordered by position
        :parcel_links,     # identified by parcel_id + parcel_link_type_id
        :tenants,          # identified by id
        :marker            # a has_one: recorded as one member, or nil for none
      ]
    end

    class Tenant < ApplicationRecord
      has_many :opening_hours, dependent: :destroy

      laforged associations: { opening_hours: { key: :day } }
    end
  ```

A forge removes a member that membership no longer includes, because a member list excludes it or withdrew it, the way assigning the collection without it would, following the association's `dependent:` option. So tracking an association declared with `dependent: :destroy` means a forge destroys a member no source includes any more, with everything recorded on it. With no `dependent:`, the row is detached by nullifying its foreign key, and kept. A row no member list names is never removed (see [When a source stops listing members](#when-a-source-stops-listing-members)).

An association that takes no options is given by its name, alone or in a list. One that takes options is given as `{ name => options }`, and a list can hold both, as in `associations: [:marker, { tenants: { key: :external_id } }]`.

Declaring a tracked association reads no database. It loads the member's class, unlike Rails' own macros, so the member model is laforged as soon as its owner is loaded. The key and the order column are derived, and `order_column:` checked, at the first recording or forge on the owner, or by `LaForge.verify_declarations!` (see [Checking declarations against the database](#checking-declarations-against-the-database)).

`laforged` raises if the model already defines a method LaForge adds, such as `forge` or `source_values`, rather than replacing it without a word. A method meant to wrap LaForge's and call `super` is defined after `laforged`.

Track the join association, not the `has_many :through` itself. `has_and_belongs_to_many` and `has_one :through` are not supported.

#### When members point at a column other than the owner's id

An association declared with `primary_key:`, such as `has_many :tenants, as: :occupiable, primary_key: :number`, links its members by that column, and LaForge builds, reads and merges members by it too. Declare the same `primary_key:` on the member's `belongs_to`, as Rails needs to keep the link when it saves the member. LaForge does not track an association that links its members by a composite key. `laforged` raises when the association declares one with `primary_key:`, `query_constraints:` or `foreign_key:`. An owner with a composite primary key can't be laforged at all, since its entries point at it by one id, and the first recording or forge on it raises (see [Checking declarations against the database](#checking-declarations-against-the-database)).

### Recording a source's members

A source provides an association's members as a list of hashes. Each hash holds the member's key and whatever the source says about the member, including the member's own tracked associations. By default the list is complete, meaning the source says these are all the members, which excludes every other member that a member list has named. Rows no member list has named are left alone (see [How membership is decided](#how-membership-is-decided)). `mode:` says otherwise: `:partial` for the members a source knows about (see [Partial lists](#partial-lists)), and `:edit` for changes to the members named (see [Edits](#edits)).

  ```ruby
    # A business directory run. The importer finds the tenants it listed before by its own means, and names them by id.
    tenants = feed['tenants'].map do |row|
      attributes = { name: row['name'], opening_hours: row['hours'].map { |hours| { day: hours['day'], opens_at: hours['opens'] } } }
      existing = place.tenants.find_by(external_id: row['id'])
      existing ? attributes.merge(id: existing.id) : attributes.merge(external_id: row['id'])
    end

    place.record_data_entries({ tenants: tenants, place_categories: [{ category_id: cafe.id }] }, business_directory)
    place.forge!
  ```

The member list stored on the place names the members by key, and keeps what the source says about each one until a forge of the place includes that member. That forge records the member's attributes on the member itself as that source's entries, exactly as if they had been recorded from the source on the member directly, and removes them from the list. It then forges the member, which applies the member's own tracked associations in turn. So:

- A member's attributes are resolved on the member, with every other source's entries on it, under its precedence rules.
- Nothing is created for a member that membership excludes. What the source said about it waits in the source's member list, and is used if membership later includes it, until the source's next list replaces it.
- The owner can be saved after recording and forged later, and nothing is lost in between.
- A new member is built as the association's own `build` would, with the association scope's attributes.
- The owner's forge forges only the members it records attributes on. A member edited in some other way is forged on its own.
- Members appear in the order of the highest precedence list that includes them. If the association's scope orders by an integer column, LaForge writes the order there, so lists cannot set that column.

#### When values from a source are also recorded on the member directly

An attribute the member already has a newer value for from the same source, recorded on the member directly, is not overwritten by an older member list. An entry's `recorded_at` is when its value was recorded, and `updated_at` keeps its usual meaning.

### Naming members

A member keyed by primary key can be named five ways:

| Passed | Meaning |
|---|---|
| `{ id: 7, name: 'Corner Café' }` | Tenant 7 is a member, and the source says these attributes about it |
| `{ name: 'Corner Café' }` | A new member with these attributes |
| `{ new: 'draft-1', name: 'Corner Café' }` | The same, with a token of the caller's that identifies the new member before it is saved (see [When the caller needs the member a forge creates](#when-the-caller-needs-the-member-a-forge-creates)) |
| a saved `Tenant` | Tenant 7 is a member; the source says nothing about its attributes |
| an unsaved `Tenant` | Raises. LaForge cannot tell which of its attributes came from the source, so pass a hash |

A saved record suits a member created or edited on its own.

  ```ruby
    tenant = place.tenants.create!(name: 'Harbor Books')
    place.record_data_entries({ tenants: [tenant] }, map_editor, mode: :partial)
  ```

Sources rarely know the host application's ids, so an importer finds each record it listed before by its own means, such as the identifier its feed uses, and names it by `id`.

An `id` must be one of the owner's current members. LaForge does not move a record from one owner to another, nor create a record with a given `id`, so naming a record that belongs to another owner, or that does not exist, raises `LaForge::InvalidValue`. Move it outside LaForge, by saving its foreign key, before an import names it under its new owner.

#### When a new member is created twice

Until a forge creates a new member, its source's member list names it by a placeholder key, `{ 'new' => token }`. A token is a string that stands in for an `id` while a member has no row, as in a new member's placeholder key and in a removed member's tombstone key. Once the owner is saved, the placeholder key is replaced by the new row's `id`. Forging again before saving reuses the member already built, rather than building another. Recording twice before a forge creates the member once, since a source's member list replaces its previous one. A new member is created twice only when:

- an importer doesn't find a member it listed before, so it lists it as new again. A complete list then also removes the old row, along with everything else recorded on it;
- two sources each list the same new member before either has been forged. LaForge cannot know they mean the same record, so the second source should find the member the first created;
- a source adds the same new member twice in single-member edits before a forge, without a token of its own (see below).

#### When the caller needs the member a forge creates

A form that adds a member often needs the record a forge creates for it, either to assign attributes no source provides before the save, or to tell its client which `id` replaced the temporary one the client used. Give the new member a token of your own as `new:`, which identifies it and lets you reference it before it is saved, then ask for the member with `new_member`. Without one, LaForge makes a random token.

  ```ruby
    place.record_data_entries({ tenants: { include: [{ new: 'draft-1', name: 'Harbor Books' }] } }, map_editor, mode: :edit)
    place.forge
    harbor_books = place.new_member(:tenants, 'draft-1') # the unsaved tenant the forge built, or nil before a forge builds one
    harbor_books.status = 'closed'
    place.save!
    place.new_member(:tenants, 'draft-1').id             # the same tenant, now saved
  ```

- A token is a non-blank String that identifies one new member among the association's new members on the owner, such as `SecureRandom.uuid` or a temporary id the client made unique. LaForge raises when another source's member list already names a new member by it, whether or not that member list has expired. It cannot tell when one source uses the same token for two different members, so a row's position in a form is a poor one.
- Recording the same token again before the save names the same new member, and creates no second one. A complete or partial list replaces what the earlier list said about it, and an edit adds to it, as for a member named by `id`.
- `new_member` returns the same record after another forge, and after a save that fails validation, when nothing was saved and the token still identifies the member.
- Once the owner is saved, its member lists name the member by `id`, and `new_member` on that owner goes on returning the saved record, so it works after `forge!` too. It returns nil once the owner is reloaded, or once a recording gives the same token to another new member.
- A new member that the tombstone matcher matches to a tombstone (see [Removed members that sources list again](#removed-members-that-sources-list-again)) is found by its token when a forge builds it, and `new_member` returns nil while the tombstone's source outranks the one that listed the new member.

### Partial lists

A source that knows only some of the members provides a partial list, recorded with `mode: :partial`. It includes, or excludes, the members it names and leaves the rest to other sources. When its next list no longer includes a member, that member is removed unless another source includes it.

  ```ruby
    # A business registry that knows only the businesses it has registered
    place.record_data_entries({ tenants: [{ id: harbor_books.id, registration_number: 'R-10' }] }, business_registry, mode: :partial)

    # Including some members and excluding others
    place.record_data_entries({ tenants: { include: [harbor_books], exclude: [corner_cafe] } }, business_registry, mode: :partial)
  ```

### Edits

An editor changes only what it names. `mode: :edit` applies a payload as single-member edits, at every level. Each member listed under `include:` is added to the source's member list, with the attributes given, each under `exclude:` is removed even if other sources include it, and the source's member list stops covering each under `forget:`. A plain list includes each member. The rest of the source's member list stays as it is.

  ```ruby
    place.record_data_entries({
      name: 'Harbor Building',
      tenants: {
        include: [
          { id: corner_cafe.id, unit: '2B', opening_hours: { include: [{ day: 6, opens_at: '10:00' }], exclude: [{ day: 7 }] } },
          { name: 'Harbor Books' } # new
        ],
        exclude: [{ id: old_florist.id }]
      }
    }, map_editor, mode: :edit)
    place.forge!
  ```

A member's nested lists in an edit are edits too, so `opening_hours` above changes two days and leaves the others to the sources that provide them.

One member at a time is the same call with one member in it.

  ```ruby
    # A map editor removing one imported tenant, and later undoing it
    place.record_data_entries({ tenants: { exclude: [corner_cafe] } }, map_editor, mode: :edit)
    place.record_data_entries({ tenants: { forget: [corner_cafe] } }, map_editor, mode: :edit)

    # A map editor removing a tenant no source lists, which the forge adds back once a source lists it
    place.record_data_entries({ tenants: { exclude: [corner_cafe], tombstone: false } }, map_editor, mode: :edit)

    # A map editor adding one category without restating the rest
    place.record_data_entries({ place_categories: [{ category_id: landmark.id }] }, map_editor, mode: :edit)
  ```

#### Several edits before a forge

Edits made before a forge add up. Each keeps what it said about a member, and the forge records them in order, so a later edit of the same attribute replaces the earlier one and an edit of another attribute keeps the first. Excluding or forgetting a member drops what earlier edits said about it.

#### What an edit can't do

- **Forget a member of a complete list.** A complete list covers every member, so forgetting one raises. Record the source's list with `mode: :partial` first.
- **Exclude a member keyed by primary key before it exists.** Exclusions name members by key only.

### Recording a Rails form

Edits also accept the shapes a Rails form submits, at every level, so a controller can record its permitted params as they are, whether or not the model declares `accepts_nested_attributes_for`.

  ```ruby
    # params[:place] => { name: 'Harbor Hall', category_ids: ['', '3', '7'],
    #                     tenants_attributes: { '0' => { id: '12', unit: '2B', opening_hours_attributes: { '0' => { id: '40', _destroy: '1' } } },
    #                                           '1' => { name: 'Florist' } } }
    place.record_data_entries(params.require(:place).permit!, map_editor, mode: :edit)
    place.forge!
  ```

- `tenants_attributes`, an array or a hash keyed by index, becomes edits of `tenants`. A member with a truthy `_destroy` is excluded by its `id`, and any other is included. A has_one's becomes its single member, or none when destroyed, and its row being destroyed with no `id` is left out, as Rails ignores it.
- Where the owner declares `accepts_nested_attributes_for`, its `reject_if:` (a Proc, a method name, or `:all_blank`) leaves out the rows it rejects, new and existing alike but never a row being destroyed, and `_destroy` counts only with `allow_destroy: true`, as when Rails assigns the rows. A new owner's rows are checked on an unsaved instance. `limit:` and `update_only:` are not applied, so recording `*_attributes` for an association that declares them raises.
- `category_ids` includes the ids listed and excludes the current members left out, so a member another source adds later, which the form never showed, is not excluded. It edits the tracked association it names, or the tracked join association a `has_many :through` goes through, such as `place_categories` for `categories`.
- Members keyed by other columns than the primary key, such as opening hours keyed by day, are named by the key of the row their `id` names.
- An `id` that names none of the owner's current members raises `ActiveRecord::RecordNotFound`, as in Rails, where members are keyed by other columns and for a has_one's row being destroyed.
- Ids may be strings, as forms submit them.
- `*_attributes` or `*_ids` for an association that is not tracked raise `LaForge::InvalidAttributeName`, rather than being recorded as an attribute LaForge cannot forge. Save such associations outside LaForge. In another mode, these shapes raise `ArgumentError`, since they describe edits.

Anything else in the form, such as an association's own metadata stored outside the member, is up to the controller. A has_one takes a complete list, so it can't be edited.

### Removed members that sources list again

Excluding a member keyed by primary key destroys it, per `dependent:`, like any removed member. Its exclusion has to outlast the row. Otherwise, when the business directory next lists the tenant, its importer finds nothing, lists it as new, and it comes back. So the exclusion keeps a **tombstone** in the row's place, holding what the member was, and the association declares how to recognize a tombstone in what a source lists.

  ```ruby
    class Place < ApplicationRecord
      has_many :tenants, as: :occupiable, dependent: :destroy

      laforged associations: {
        tenants: { tombstone_matcher: ->(tenant, tombstones) { tombstones.find { |tombstone| tombstone.name == tenant.name } } }
      }
    end
  ```

The matcher receives an unsaved member built from what a source provided, and an unsaved member for each tombstone, built from what it was. It returns the tombstone the member is, or nil. It can use a fuzzy matcher, such as one that scores addresses.

  ```ruby
    place.record_data_entries({ tenants_attributes: [{ id: 12, _destroy: '1' }] }, map_editor, mode: :edit)
    place.forge!                        # Tenant 12 is destroyed, and the map editor's list keeps its tombstone
    place.data_entries.tombstones(:tenants)  # => [#<LaForge::Tombstone source: map_editor, attributes: { 'name' => 'Corner Café', ... }, excluded_at: ...>]
  ```

- **Each forge** checks the new members that member lists name against the tombstones, before membership is decided. A member a tombstone matches is decided as the excluded member, so the forge doesn't add it back when a source with a lower precedence than the excluding source's lists it, and does when one with a higher precedence lists it, which creates it and drops the tombstone.
- **Code that creates members itself,** such as an importer that builds and saves a tenant rather than listing it on the place, asks before saving a new one. `LaForge.resolved_tombstone(tenant, source)` returns the tombstone that would decide the tenant's membership against `source` listing it, which is one that matches the tenant and whose source outranks `source`, or nil when there is none. It only reads, so the code decides whether to save the tenant. Other sources' member lists aren't weighed, so a higher precedence complete list can still exclude a tenant it returns nil for.
- **A tombstone lasts** through the excluding source's later lists, until the source forgets it with `place.record_data_entries({ tenants: { forget: [tombstone] } }, map_editor, mode: :edit)`. Once forgotten, the member comes back, as a new member, only when a source lists it again with its attributes. The same applies once the exclusion expires or while the excluding source is inactive. Withdrawing the source drops its tombstones too.
- **Associations that need no tombstones:** join rows and associations with `key:` name something that outlasts the row, so their exclusions hold already, and a has_one takes only complete lists. Declaring `tombstone_matcher:` on a has_one raises at once, and on join rows or with `key:` at the first recording or forge on the owner, once LaForge has derived the key and read the primary key.

Excluding a member keyed by primary key without a `tombstone_matcher` raises `ArgumentError` when the exclusion is recorded, naming what to declare, since the forge would otherwise add the member back when the next import lists it. To have the forge add the member back, exclude it without a tombstone (see [Removing a member that sources can add back](#removing-a-member-that-sources-can-add-back)).

#### When the source that excluded a member adds it again

A source's later recording replaces its earlier one, so a source that includes a new member the tombstone matcher matches to its own tombstone forgets that tombstone, as a `forget:` edit would, and the next forge builds the member as a new one.

  ```ruby
    place.record_data_entries({ tenants: { exclude: [corner_cafe] } }, map_editor, mode: :edit)
    place.forge!                        # Corner Café is destroyed, and the map editor's list keeps its tombstone

    place.record_data_entries({ tenants: { include: [{ name: 'Corner Café' }] } }, map_editor, mode: :edit)
    place.tombstones(:tenants)          # => [], forgotten when the inclusion was recorded
    place.forge!                        # a new Corner Café is created
  ```

The same happens for a new member in a partial list. Only the source's own tombstone is forgotten. A tombstone another source keeps for the member still decides it at the forge, so the forge doesn't add the member while that source outranks the one listing it.

#### Removing a member that sources can add back

Some removals should last only until a source lists the member. An editor might remove a tenant that no source lists, such as one created before the association was tracked. Exclude it with `tombstone: false`, beside `exclude:` in an edit or a partial list. It applies to every exclusion in that hash. The option is named for what would otherwise stop a lower precedence source from adding the member back after the forge. For a tenant, which is keyed by primary key, that is a tombstone. A member keyed by its columns, such as a category, never gets one. What would stop a lower precedence source is then the exclusion itself, and the option drops that instead.

  ```ruby
    place.record_data_entries({ tenants: { exclude: [corner_cafe], tombstone: false } }, map_editor, mode: :edit)
    place.forge!                        # Corner Café is destroyed, and the map editor's list keeps nothing for it
    place.tombstones(:tenants)          # => []

    place.record_data_entries({ tenants: [{ name: 'Corner Café' }] }, business_directory, mode: :partial)
    place.forge!                        # a new Corner Café is created, whatever the precedence of the source that lists it
  ```

- **The forge removes the member** as any exclusion would, then the source's member list forgets it, as a `forget:` edit does. It keeps neither the exclusion nor a tombstone, and a member list left with nothing else is destroyed. Until then, `forge_diff` shows the member removed and `member_sources` shows the source excluding it.
- **The forge adds the member back when a source lists it,** whatever that source's precedence, unless another source's exclusion or tombstone still stops it. A member keyed by primary key comes back as a new member, with a new `id`. A member keyed by its columns, such as a category, comes back as it was.
- **It needs no `tombstone_matcher:`**, since nothing has to recognize the member later.
- **An exclusion that doesn't decide the member at the forge stays,** such as one that has expired, until a forge removes the member or the source forgets it.
- **Excluding the source's own tombstone this way** drops the tombstone at the next forge.

##### When another source includes the member

Recording `tombstone: false` raises while another source's member list includes the member, naming that source, whether it ranks above or below and whether it is active or not, unless that member list or its inclusion has expired. That member list would still name the member once the forge removed it, so the next forge would add it back, or it would name a row that is gone. Leave out `tombstone: false` for an exclusion that stops lower precedence sources from adding the member back, or exclude it this way once that source's member list no longer includes it. A member list another source records after the exclusion and before the forge isn't checked. If it includes the member and outranks the excluding source, the forge keeps the member and the exclusion stays. If it ranks below, a member keyed by its columns comes back at the next forge, and a member keyed by primary key stays named there by an `id` whose row is gone, which forges skip with a warning.

##### Complete lists and has_one

A complete list goes on excluding every member it leaves out, so `tombstone: false` raises for an edit to a source with a complete list. Record the source's member list with `mode: :partial` first. A has_one has no exclusions; record `nil` to remove its member.

### How membership is decided

Membership is decided member by member. The highest precedence member list that covers a member decides it. A complete list covers every member, and a partial list only the members it names. So a complete list from a higher precedence source excludes members that lower partial lists add, and a source that only adds members needs to rank above the complete lists it adds to.

An association ranks its sources as an attribute does, by the association's name: the owner's order for the association, as `place.update_precedence_order([map_editor, cadastre], attribute: :tenants)`, then the owner's order for every attribute, then the model's orders and the global order (see [Precedence](#precedence)). The owner's rules don't rank its members' own attributes, which follow each member's rules.

**Rows no member list has named are left alone,** by complete lists as well as partial lists. LaForge cannot tell a row created before an association was tracked from one created outside LaForge since, so it removes neither. A complete list only excludes members that some member list has named, by its key, in an include, exclude or withdrawal.

- **Adopting LaForge on an existing model needs no backfill.** An importer's first complete list names the rows it finds, by `id`, and from then on a complete list that stops naming one removes it. Rows that no feed mentions stay until someone removes them explicitly, such as an editor's exclusion.
- **A row nobody lists stays,** such as one added by hand outside LaForge, until a source names it.
- **Destroying a member list forgets what it named.** Its members are then rows no member list has named, and are left alone. To retract what a source said, so that its members are removed unless another source includes them, withdraw it instead (see [When a source stops listing members](#when-a-source-stops-listing-members)).

A `precedence:` given while recording covers everything the payload says, as it does for attributes recorded directly: the member list's say on membership, and every attribute of every member hash, down through nested lists. When the forge records a member's attributes, it gives each one a per-record rule for that source.

  ```ruby
    place.record_data_entries({ tenants: [{ id: 7, registration_number: 'R-10', unit: '2B' }] }, business_registry, precedence: 100)
    # the registry decides Tenant 7's membership, registration_number and unit on this place, at 100
  ```

- **A member passed as a saved record** says nothing about its attributes, so the precedence covers only its membership.
- **Everything in the hash gets it.** To make a source authoritative for one attribute only, record that attribute in its own call, or use a rule.
- **It writes one rule per member and attribute.** For "this source always outranks the others on this attribute", one model-wide rule is the better fit.

  ```ruby
    Tenant.update_attribute_source_precedence(:registration_number, business_registry, 100)
  ```

#### When one member needs its own order

To rank the sources differently for one member, such as when an editor confirms that the cadastre is right to exclude one tenant the business directory lists, set the owner's precedence order for that member. It ranks the member lists deciding that member's membership above the owner's order for the association, and the sources it doesn't list keep that order below them. It ranks nothing else, so the member's own attributes keep following the member's own rules.

  ```ruby
    place.update_precedence_order([cadastre], attribute: :tenants, member: tenant, expires_at: 1.month.from_now)
    place.forge!                       # the cadastre's exclusion decides this tenant, the directory still decides the others
    place.precedence_order(attribute: :tenants, member: tenant)
    # => [{ source: cadastre, level: :member, precedence: 1, ruleset: nil, expires_at: ... }, { source: map_editor, level: :global, ... }, ...]
    place.update_precedence_order(nil, attribute: :tenants, member: tenant) # back to the association's order
  ```

`member:` takes a saved member, its key hash, such as `{ id: 7 }` or `{ category_id: 3 }`, or a tombstone. A member with no id yet raises, so save it first, as the `forge!` that creates it does. So does a saved member of another owner, since the order would rank nothing. The order is one of the owner's own rules, saved with the owner, and applies whatever its ruleset. `skip_record_levels` skips it with the owner's other rules for the association. A has_many takes it; a has_one is ranked as a whole.

It expires at a time only, with `expires_at:`, since membership expires only at a time. `expires_on:` and `expires_when:` raise. To end it together with another rule, such as the member's own order for an attribute that expires on a source, subscribe to `LaForge::PrecedenceRule::CHANGED` and give one rule the `expires_at` the other gets (see [Following changes](#following-changes)).

The order stays with the member's key:

- **A member removed by an exclusion** keeps it, named by the tombstone's key as the member lists name the member, so the exclusion keeps its rank when a source lists the member again. When a forge builds the member again for that tombstone, the order names its new id.
- **A member keyed by primary key that no member list names once it's gone**, whether a forge removed it or the application destroyed it, loses it, so a new row that takes its id isn't ranked by it. A forge's removal drops it at the owner's save, so a later forge before the save that keeps the member keeps the order too.
- **A member keyed by its columns** keeps it when its row goes, as its key still names the same member.
- **The owner's destroy** deletes it with the owner's other rules, publishing nothing.

### Keys

- A member list cannot name the same member twice.
- With a key other than the primary key, every member a member list names needs a value for each key column. A current row missing a key value cannot be identified across sources, so forging leaves it alone, even when a complete list excludes every other member.
- Forging raises `LaForge::DuplicateMemberKey` when several current rows share a key, since LaForge cannot tell which one a source means. A unique index on the owner and key columns prevents this.
- Keys other than the primary key must be stable. A row whose key is edited becomes a different member. A source listing the old key gets a new row, and a complete list removes the edited one.
- With a key other than the primary key, a member belongs to one owner. When a source starts listing a member under another owner, the new owner gets a new row, built from what the source provides, and the old owner's row is removed when its sources stop including it, along with everything else recorded on it.

### When a member can't be created

When membership includes a member named by `id` that is no longer one of the owner's members, because it was moved, or deleted without callbacks, after the source named it, the forge skips it, logs a warning and lists it under `skipped:` in `forge_diff`. LaForge does not recreate a record with a given `id`; a source that lists it without one creates a new member. A member destroyed with its callbacks is no longer named (see [When the application destroys a member](#when-the-application-destroys-a-member)).

With a key other than the primary key, when membership includes a member that does not exist and no member list says anything about it besides its key, the forge builds the member from its key. This happens when a source lists a member by key alone, and when a member was removed and destroyed, taking what was recorded on it, and membership later includes it again, such as when a map editor undoes an exclusion. If that member is invalid, as an opening hour without a time would be, the forge skips it in the same way, until a source lists it with its attributes.

### When a source stops listing members

A member that membership no longer includes is removed the way assigning the collection without it would remove it, following the association's `dependent:` option: destroyed for `:destroy`, deleted for `:delete_all`, and detached by nullifying its foreign key otherwise. Everything recorded on a destroyed member goes with it.

When a source's member list drops a member that another source keeps, because its complete list leaves the member out, or its partial list excludes it or stops including it, the forge withdraws the source from that member. Its entries on the member are destroyed when the owner is saved, and its member lists for the member's own tracked associations are withdrawn in turn, down every level. Each of the member's attributes then falls back to the other sources' entries. An attribute no other source has an entry for keeps its value, as it does when `withdraw_source` destroys a record's entries, so withdrawing never leaves a member invalid. A partial list that stops including a member whose inclusion has expired, or one an expired member list included, doesn't withdraw the source from it, so the source's entries on that member keep counting until they expire or are withdrawn (see [Expiring one member](#expiring-one-member)).

When values from a source are recorded on a member directly and a complete list from the same source is recorded on its owner, that list should include the member, since a complete list covers every member.

When an import no longer provides a record at all, choose between three things, as for attributes:

- **Retract what the source said:** `withdraw_source` destroys the source's attribute entries and withdraws every member it listed, so the next forge removes those members unless another source includes them. What its member lists said about members not yet recorded on them is dropped, and the next forge withdraws the source from every member another source keeps, as above.
- **Stop using what the source said, and keep it:** `expire_data_entries` expires the source's member lists and its entries on the members they name, and removes no member (see [When the expired source listed members](#when-the-expired-source-listed-members)). For chosen members only, see [When a source stops providing some members](#when-a-source-stops-providing-some-members).
- **Stop tracking what the source said:** destroying the source's entries leaves the association as it is. The members the source added stay, as attribute values stay when their entries are destroyed, and are treated from then on as rows no member list has named, which every member list leaves alone.

  ```ruby
    place.withdraw_source(business_registry)
    place.forge!
  ```

#### When a source stops providing some members

`expire_members` stops using what the source provides for chosen members of one tracked association, and keeps it, as `expire_data_entries` does for the whole record. The source's inclusion or exclusion of each member expires, staying an inclusion or an exclusion, as an expiry given in an edit does, and so do the source's entries on the member, down every level. The source's other members stay as they are. Members are given as records, key hashes or tombstones, checked as a member list checks them, so a member a forge built and the owner has not saved can't be named yet. To have members expire at a later time, give the expiry in an edit instead, which expires the source's inclusion or exclusion of each member and the values the edit passes with it, but not the source's other entries on the member (see [Expiring one member](#expiring-one-member)).

  ```ruby
    expired = [corner_cafe, harbor_books]
    place.forge! { place.expire_members(:tenants, expired, business_directory) }
    (place.unlisted_members(:tenants) & expired).each(&:archive!) # those no member list includes
  ```

Other sources decide each member's membership once the source's coverage of it has expired. Its attributes fall back to their entries when the owner is forged before it is saved, as in the example; after the save, forging the member does it. An attribute no other source provides keeps its value. A member only the source included stays, as a row no member list includes, for the importer to remove (see [When the application destroys a member](#when-the-application-destroys-a-member)). A member the source's member list doesn't cover keeps that, and so does every member of a member list that has expired as a whole; only the source's entries on it expire.

The source's member list counts for the member again once the source lists it again. A partial list the source records later without the member doesn't withdraw it, since its inclusion no longer counts, so a member only the source included stays for the importer to remove. Expiring doesn't end what other sources' expiries wait on; only a recording from the source does.

The owner's save writes the expiries, and what expired stays readable through `source_values`.

`expire_members` raises for a has_one, whose member list is complete. To expire what the source provides for it, call `expire_data_entries(source, attributes: [:marker])` on the owner. It also raises for a source whose complete list has not expired, since a complete list covers every member and can't stop covering one. An importer with complete lists records the source's list again without the members it no longer provides, or records it with `mode: :partial` to expire members one by one. A member that is not the owner's and that the source's member list doesn't cover is left alone, as `expire_data_entries` leaves alone what the source never provided, so an importer can pass members a forge has already removed.

### When the application destroys a member

Destroying a member outside a forge, as an importer does with the members `unlisted_members` returns, has every member list on its owner stop naming it, including those of inactive sources and expired ones. The next forge then neither builds it again nor skips it with a warning. What the member lists held pending for it goes too. A destroy through the owner counts too, such as `_destroy` in nested attributes followed by the owner's save, or assigning a has_one another member.

  ```ruby
    place.unlisted_members(:tenants).each(&:destroy!)
    place.reload.forge!                                  # no member list names them now
  ```

- **An exclusion stays**, with its expiry, so a lower precedence source listing the member again doesn't add it back. For a member named by its id, in an association with a `tombstone_matcher:`, the exclusion gets a tombstone, as when a forge removes the member, so the matcher recognizes the member when a source lists it again (see [Removed members that sources list again](#removed-members-that-sources-list-again)). An exclusion with `tombstone: false` goes, as it keeps nothing once its member is gone.
- **A member the forge removes** leaves the member lists as the forge left them, and **a member destroyed with its owner** leaves them to go with the owner, through whichever association destroys it.
- **A scoped association** forgets the member only when its scope finds the member, checked before the row goes, so two associations that split one table, such as `where(kind: 'holiday')` and `where.not(kind: 'holiday')`, keep each other's members.
- **A member list left covering nothing** stays until the owner's next forge destroys it.
- **An owner loaded before the destroy** keeps the member lists it loaded, unless the member was destroyed through it, as `place.tenants.destroy(tenant)` does. Reload it before forging it. A member list of that owner with unsaved changes of its own is changed in memory, and the owner's save writes both. When the destroy is rolled back, its loaded member lists get their values back.
- **The owner of the owner** keeps what its member lists hold pending for the owner, such as an `opening_hours:` list for a tenant, until its next forge records it on the owner, which can build the destroyed member again. Forge it before destroying members below it.
- **Destroying many members** costs, for each member, a query for each scoped association on its owner's foreign key, a write for each member list that names it, and a query to load its owner unless the member was loaded through the owner's association with its inverse set, which Rails doesn't set for a scoped association unless `automatic_scope_inversing` is on. A member keyed by primary key also costs a query for its owner's orders for single members of the association, unless the owner's rules are loaded, and a write for each order for that member renamed or destroyed (see [When one member needs its own order](#when-one-member-needs-its-own-order)). Each changed member list is saved with the destroy, in its transaction, and keeps its `recorded_at`.

LaForge finds the owner through the member's `belongs_to`, which declares the same `primary_key:` as the owner's association, as Rails needs to keep the link. A member model with no such `belongs_to` raises when the owner's tracked associations are first used, naming the `belongs_to` to add. An association with `primary_key:` needs a `belongs_to` with that `primary_key:` even when the member model has another on the same foreign key, such as one by id for another association.

#### When models load on first use

The member's model has the callback once it is laforged, which its owner's `laforged` call does when the owner's model loads. In an application that loads models on first use, such as Rails with `eager_load` off, call `laforged` on the member's model too, so destroying a member before its owner's model has loaded forgets it.

#### When rows are deleted without callbacks

`delete`, `delete_all` and SQL skip the callback, so the member lists go on naming the member. Before the next forge, have each source with a partial list forget it with an edit, and record each complete list again without it:

  ```ruby
    place.record_data_entries({ tenants: { forget: [{ id: 7 }] } }, map_editor, mode: :edit)
  ```

### How it works

Each source's member list for an association is one data entry on the owner, named after the association:

- A complete list is stored as an array of member keys, such as `[{ 'id' => 7 }, { 'id' => 9 }]`, or as `{ 'include' => [...], 'withdrawn' => [...] }` while it remembers members it used to include.
- A partial list is stored as `{ 'partial' => true, 'include' => [...], 'exclude' => [...], 'withdrawn' => [...] }`, with `'tombstones' => [...]` when it has excluded members whose rows are gone; they are excluded by `{ 'tombstone' => '<token>' }`. `'no_tombstone' => [...]` holds the keys of the members it excludes with `tombstone: false`, until a forge leaves them out. `withdrawn` holds the keys of members the source used to include, until the next forge has acted on them; see below.
- What a source said about a member besides its key waits under `'pending'`, with when it was said, until a forge records it on the member. A complete list with anything pending is stored as `{ 'include' => [...], 'pending' => [...] }`.
- A new member is keyed `{ 'new' => '<token>' }` until the forge that creates it is saved. The token is the one given as `new:`, or a random one.

Everything else is ordinary data entries on the members themselves. A forge of the owner then:

1. Names each new member that the association's tombstone matcher recognizes by that tombstone's key.
2. Decides membership member by member, from the highest-precedence member list that covers each.
3. Finds or builds each included member, and records on it what the member lists hold pending for it, oldest first.
4. Withdraws each source whose member list excludes or withdrew a member it keeps from that member.
5. Forges the members it recorded on or withdrew from, which applies their own tracked associations the same way.
6. Removes what it recorded from the member lists' pending, forgets the members excluded with `tombstone: false` that it leaves out, and drops the withdrawn keys it has acted on. A partial list left with nothing in it is destroyed.
7. Keeps a tombstone for each member keyed by primary key that it removes because a member list excludes it with a tombstone, and names it by the tombstone's key in every member list.
8. Removes the members membership no longer includes, per the association's `dependent:` option.

Nothing is written until the owner is saved. Once it is, the member lists name new members by their ids, and the entries step 4 withdrew are destroyed.

The withdrawn keys exist because LaForge leaves alone rows that no member list has named. A member that a member list stops naming, or that `withdraw_source` withdraws, would otherwise look like such a row, and stay. The withdrawn keys mark it for one forge, which removes it unless another source includes it, and withdraws the source from it if it is kept. Then they go.

### Inspecting associations

  ```ruby
    place.source_values(:tenants)        # => { business_directory => [{ 'id' => 7, 'name' => 'Corner Café' }], ... }, including what member lists hold for members not yet recorded on
    Place.source_values(:tenants, records: places)                  # the same for many records, in a constant number of queries
    place.new_member(:tenants, 'draft-1') # => the tenant a forge of this place built for the new member with the token 'draft-1', or nil
    place.member_sources(:tenants, id: 7)
    # => { membership: map_editor, decided_by: map_editor, decision: :include, listed_by: [map_editor, business_directory], excluded_by: [],
    #      attributes: { 'name' => business_directory } }
    place.unlisted_members(:tenants)     # => the saved tenants no member list that counts includes
    place.forge_diff['tenants']          # => { added: [...], removed: [...], changed: [...] }, and skipped: when any would be; a new member is added as its attributes
  ```

`decided_by` names the source whose member list decides the member's membership, ranked as a forge ranks it, an order for that member included, and `decision` says whether that list includes it, `:include`, or excludes it, `:exclude`. Both are nil when no member list that counts names the member, included or excluded, so an exclusion that decides is told apart from a member nothing decides. A complete list alone doesn't decide a member it doesn't name, as a forge leaves such a member as it is. `excluded_by` names every partial list excluding the member, whatever its rank.

A member's own `data_source_keys` and `data_source?` count only the sources with entries on the member. A source that lists the member without saying anything about it, such as a map editor including it by its member key, is not among them; `member_sources` on the owner names it. So an orphan check that asks whether another source still claims a member should check both.

  ```ruby
    tenant.withdraw_source(business_registry)
    listed_by = place.member_sources(:tenants, id: tenant.id)[:listed_by] - [business_registry]
    tenant.archive! if listed_by.empty? && tenant.data_entries.without_source(business_registry).empty?
  ```

A forge leaves alone the members no member list that counts includes. They are rows no member list has named, and members only an expired member list or an inactive source's member list included. `unlisted_members` returns them, and deletes nothing, so the importer decides what to do with them after its run, such as archiving them.

  ```ruby
    place.forge!
    place.unlisted_members(:tenants).each(&:archive!)
  ```

`spec/lib/association_importer_scenarios_spec.rb` walks through these cases over several import runs, and `spec/lib/association_capabilities_spec.rb` covers each capability.

## Releasing

Release Please opens or updates a release PR when a releasable change lands on `master`. Merging the release PR tags the version and publishes `combinaut_laforge` to [GitHub Packages](https://rubygems.pkg.github.com/combinaut).

Squash-merge PRs and use a Conventional Commit title as the squash commit title. To mark a breaking change with a footer, edit the squash commit message when merging. A footer only in the PR description has no effect.

| PR title or squash commit footer | Release |
|---|---|
| A type with `!` (e.g. `feat!:`) or a `BREAKING CHANGE:` footer in the squash commit message. Check the commit title and message in the merge dialog: for a one-commit PR GitHub may use the commit title, not the PR title | major |
| `fix:`, `perf:`, `revert:` | Patch (1.1.0 → 1.1.1) |
| `feat:`, `feature:` | Minor (1.1.0 → 1.2.0) |
| `chore:`, `docs:`, `ci:`, `test:`, `refactor:`, `style:`, `build:` | No release on their own |
| Other non-breaking types | No release |

If publishing fails and the version is missing from GitHub Packages, run the CI/CD workflow from `master` using **Actions → Run workflow** and enter the exact existing release tag.

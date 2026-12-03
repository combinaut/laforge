# Changelog

## [1.2.0](https://github.com/combinaut/laforge/compare/v1.1.0...v1.2.0) (2026-12-03)


### ⚠ BREAKING CHANGES

* rename the data sources' `name` column to `key`
* give a new source the precedence it is given in every ruleset

### Features

* add `skip_record_levels`, which skips a record's own rules ([2e62604](https://github.com/combinaut/laforge/commit/2e626041ee9ed8073531b837423153b9e45df82a))
* add `skip_record_levels`, which skips a record's own rules ([e100761](https://github.com/combinaut/laforge/commit/e1007613c92f1fd3c475c6c3b481ed22ed33cebb))
* add `unlisted_members`, which returns the members no member list that counts includes ([202ece7](https://github.com/combinaut/laforge/commit/202ece72734fa0aa58ea7fc6c8e523d12050d96b))
* expire a source's entries on a record with `expire_data_entries` ([f512152](https://github.com/combinaut/laforge/commit/f5121523edd2e05cc17892a90be0bcec5aecc647))
* expire a source's entries on a record with `expire_data_entries` ([87a78a0](https://github.com/combinaut/laforge/commit/87a78a08716e42d3cbff7f4fc6dc9a22108b7ca4))
* expire a source's entries on the members its expired member lists name ([f1fe177](https://github.com/combinaut/laforge/commit/f1fe177e03c01fbfe0ca49e43f36c465f2ae2d8b))
* list inactive sources in a precedence order with `include_inactive: true` ([1087440](https://github.com/combinaut/laforge/commit/108744024f7ab764f1ea881e8e7a020e9904ed4d))
* read the sources of `precedence_order` through `PrecedenceCache` ([851f314](https://github.com/combinaut/laforge/commit/851f314b50db15dcf47ba5e730f531321c1fbc20))
* read the sources of `precedence_order` through `PrecedenceCache` ([bedd8c3](https://github.com/combinaut/laforge/commit/bedd8c3ecbd59d9162990afee921d98f2f37b33e))
* rename the data sources' `name` column to `key` ([1fd0f55](https://github.com/combinaut/laforge/commit/1fd0f55479ffd49e5e0da6520e0d01ffe13c8e6d))


### Bug Fixes

* declare a tracked association without reading the database ([112959f](https://github.com/combinaut/laforge/commit/112959f07f8dd5f6acb1cea54c2f2a138335d3b0))
* declare a tracked association without reading the database ([7829c77](https://github.com/combinaut/laforge/commit/7829c7788ad6b58d67ac4cc82f6298d422bd424b))
* drop a member a forge built once no member list includes it ([2904d9d](https://github.com/combinaut/laforge/commit/2904d9d5b3ae8120b3d07a211b81b2c6f13c1a6a))
* expire the source's entries on every row with a listed key ([97dbd9c](https://github.com/combinaut/laforge/commit/97dbd9c08751d5fbc67244477ba0e94dc92607d8))
* follow-ups to expire_data_entries for expired member lists ([5b9b666](https://github.com/combinaut/laforge/commit/5b9b666a954249b9f27eb4489ae3566afbbdcfb3))
* forge a member at its owner's forge only when an entry newly counts as expired, down every level ([fe5df3e](https://github.com/combinaut/laforge/commit/fe5df3e135baaf6dbe99bb032bb934624b42587d))
* give a new source the precedence it is given in every ruleset ([eb92d92](https://github.com/combinaut/laforge/commit/eb92d92c60eadacc7e10b1c069861027d3bf821f))
* name a member the same way in every member list of the association, expired or not ([84d782b](https://github.com/combinaut/laforge/commit/84d782b31ca177f609f961d706ceba7139b4b627))
* name the call in the errors of `expire_data_entries` and of recording ([ea67ff7](https://github.com/combinaut/laforge/commit/ea67ff76bc9cef3b8edecf7549a997792d17dafc))
* withdraw the members of an expired member list when its source is withdrawn ([fbeacfd](https://github.com/combinaut/laforge/commit/fbeacfd6a3044e6ed211e923af2a005a5f74adc5))


### Performance Improvements

* preload the members `expire_data_entries` reaches two levels deep ([cca86d3](https://github.com/combinaut/laforge/commit/cca86d30cd8b275b3a05ebf829ec0b602ba8629f))

## [1.1.0](https://github.com/combinaut/laforge/compare/v1.0.0...v1.1.0) (2026-11-30)


### Features

* release with release-please and publish to GitHub Packages ([#52](https://github.com/combinaut/laforge/issues/52)) ([b413fbf](https://github.com/combinaut/laforge/commit/b413fbff33d8d478638c2a60ecf9dc83ddb88bed))

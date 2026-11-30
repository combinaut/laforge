$:.push File.expand_path("../lib", __FILE__)

# Maintain your gem's version:
require "laforge/version"

# Describe your gem and declare its dependencies:
Gem::Specification.new do |s|
  s.name        = "combinaut_laforge"
  s.version     = LaForge::VERSION
  s.authors     = ["Nicholas Jakobsen"]
  s.email       = ["nicholas@combinaut.ca"]
  s.homepage    = "https://github.com/combinaut/laforge"
  s.summary     = "LaForge is a gem that makes it easy to build records using data from several data sources"
  s.description = "LaForge is a gem that makes it easy to build records using data from several data sources. It aims to facilitate management of which data sources a record is assembled from, and to perform the actual data assembly in order to output a record."
  s.license     = "MIT"
  s.metadata = {
    "allowed_push_host" => "https://rubygems.pkg.github.com/combinaut",
    "github_repo" => "ssh://github.com/combinaut/laforge"
  }

  s.files = Dir["{app,config,db,lib}/**/*", "MIT-LICENSE", "Rakefile", "Readme.md"]

  s.add_dependency 'activemodel', '>= 8.1.4.1'
  s.add_dependency 'activerecord', '>= 8.1.4.1'
  s.add_dependency 'activesupport', '>= 8.1.4.1'
  s.add_dependency 'railties', '>= 8.1.4.1'

  s.add_development_dependency 'combustion', '~> 1.3'
  s.add_development_dependency 'mysql2', '~> 0.5.5'
  s.add_development_dependency 'rspec-rails'
end

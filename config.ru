require 'rubygems'
require 'bundler'

Bundler.require :default, :development
require 'laforge'

Combustion.initialize! :active_record, :action_controller
run Combustion::Application

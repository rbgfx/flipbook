# frozen_string_literal: true

require "bundler/gem_tasks"
require "rake/testtask"

Rake::TestTask.new(:test) do |task|
  task.libs << "test"
  task.pattern = "test/**/*_test.rb"
  # Many tests wait for commands that they start.
  task.options = "--parallel=process"
end

task verify: :test
task default: :verify

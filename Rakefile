# frozen_string_literal: true

require "open3"
require "rspec/core/rake_task"

desc "Check Ruby syntax and fail on warnings"
task :syntax do
  FileList["lib/**/*.rb", "spec/**/*.rb", "value_record.gemspec", "Rakefile"].each do |file|
    _, stderr, status = Open3.capture3(RbConfig.ruby, "-wc", file)
    abort stderr unless status.success? && stderr.empty?
  end
end

desc "Run StandardRB"
task :lint do
  sh "bundle exec standardrb"
end

RSpec::Core::RakeTask.new(:spec)

desc "Check load and dependency isolation in fresh Ruby processes"
RSpec::Core::RakeTask.new(:isolation) do |task|
  task.rspec_opts = "--tag isolation"
end

task default: %i[syntax lint spec isolation]

require_relative "lib/kitchen/driver/utm_version"

Gem::Specification.new do |spec|
  spec.name = "kitchen-utm"
  spec.version = Kitchen::Driver::UTM_VERSION
  spec.authors = ["Dan Webb"]
  spec.summary = "Run Test Kitchen instances on UTM"
  spec.homepage = "https://github.com/test-kitchen/kitchen-utm"
  spec.license = "Apache-2.0"
  spec.required_ruby_version = ">= 3.1"
  spec.files = Dir["lib/**/*.rb", "README.md", "LICENSE", "NOTICE", "GLOSSARY.md", "docs/adr/*.md"]
  spec.add_dependency "fiddle", "~> 1.1"
  spec.add_dependency "test-kitchen", ">= 4.3.0", "< 6"
  spec.add_dependency "mixlib-shellout", "~> 3.0"
  spec.add_dependency "rexml", "~> 3.4"
end

require "log"
require "yaml"
require "digest/sha256"
require "matter"

module Elica::Rangehood
  Log = ::Log.for("elica_rangehood")
end

require "./elica_rangehood/spi_device"
require "./elica_rangehood/cc1101"
require "./elica_rangehood/waveform_player"
require "./elica_rangehood/came_protocol"
require "./elica_rangehood/rangehood_control"
require "./elica_rangehood/state_machine"
require "./elica_rangehood/config"
require "./elica_rangehood/radio"
require "./elica_rangehood/hood"
require "./elica_rangehood/bridge"

module Elica::Rangehood
  VERSION = {{ `shards version "#{__DIR__}"`.chomp.stringify }}

  # Matter's SoftwareVersion: 1.4.2 is 1_004_002, so every release increases it
  SOFTWARE_VERSION = VERSION.split('.').first(3).map(&.to_u32).reduce(0_u32) { |total, part| total * 1000 + part }
end

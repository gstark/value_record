# frozen_string_literal: true

require "value_record/adapter"
require "value_record/arel"
require "value_record/associations"
require "value_record/config"
require "value_record/connection_pool"
require "value_record/connection_provider"
require "value_record/errors"
require "value_record/instrumentation"
require "value_record/persistence"
require "value_record/projection"
require "value_record/querying"
require "value_record/record"
require "value_record/relation"
require "value_record/result"
require "value_record/row_mapper"
require "value_record/schema"
require "value_record/scoping"
require "value_record/sql_expression"
require "value_record/types"
require "value_record/value_freezer"
require "value_record/version"

module ValueRecord
end

ValueRecord::Record.extend(ValueRecord::Querying)
ValueRecord::Record.extend(ValueRecord::Scoping)
ValueRecord::Record.extend(ValueRecord::Persistence)
ValueRecord::Record.extend(ValueRecord::Associations::Declarations)

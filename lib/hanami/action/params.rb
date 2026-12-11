# frozen_string_literal: true

require "rack/request"
require "rack/multipart"
# Loads Rack::QueryParser, which RACK_PARSING_ERRORS refers to when this file loads. In Rack 3,
# `rack/request` loads it already, but in Rack 2 it does not. Remove this when we drop Rack 2.
require "rack/utils"
require "hanami/utils/hash"

module Hanami
  class Action
    # Provides access to params included in a Rack request.
    #
    # Offers useful access to params via methods like {#[]}, {#get} and {#to_h}.
    #
    # These params are available via {Request#params}.
    #
    # This class is used by default when {Hanami::Action::Validatable} is not included, or when no
    # {Validatable::ClassMethods#params params} validation schema is defined.
    #
    # @see Hanami::Action::Request#params

    # A set of params requested by the client.
    #
    # Extracts the relevant params from a Rack env (query string, request body, and path params
    # placed in `env["router.path_params"]` by the router), or from a plain hash passed for
    # convenience in tests.
    #
    # Path params have precedence over body params of the same name, and body params have
    # precedence over query string params of the same name. To read the params from one source on
    # its own, use {#path}, {#query} and {#body}.
    #
    # @since 0.1.0
    class Params
      # @api private
      EMPTY_PARAMS = {}.freeze

      # Errors raised by Rack when a query string or form body cannot be parsed into params.
      #
      # Multipart errors are included because a multipart body reaches Rack's parser here when the
      # action does not accept multipart, so BodyParser skips it. Rack raises a plain `EOFError` for
      # some malformed multipart bodies. `BoundaryTooLongError` exists only in Rack 3.1 and later.
      #
      # `QueryLimitError` covers params that are nested too deeply, too many params, and a query
      # that is too large. (`ParamsTooDeepError` is an alias for it.)
      #
      # @api private
      RACK_PARSING_ERRORS = [
        ::Rack::QueryParser::ParameterTypeError,
        ::Rack::QueryParser::InvalidParameterError,
        ::Rack::QueryParser::QueryLimitError,
        ::EOFError,
        ::Rack::Multipart::MultipartPartLimitError,
        ::Rack::Multipart::MultipartTotalPartLimitError,
        (::Rack::Multipart::BoundaryTooLongError if defined?(::Rack::Multipart::BoundaryTooLongError))
      ].compact.freeze

      # The params from each source on their own, for {#path}, {#query} and {#body}.
      #
      # @api private
      Sources = Struct.new(:path, :query, :body)
      private_constant :Sources

      # @api private
      EMPTY_SOURCES = Sources.new.freeze
      private_constant :EMPTY_SOURCES

      # @api private
      FORM_CONTENT_TYPE = %r{\A(?:application/x-www-form-urlencoded|multipart/form-data)}i
      private_constant :FORM_CONTENT_TYPE

      # Params errors
      #
      # @since 1.1.0
      class Errors < SimpleDelegator
        # @since 1.1.0
        # @api private
        def initialize(errors = {})
          super(errors.dup)
        end

        # Add an error to the param validations
        #
        # This has a semantic similar to `Hash#dig` where you use a set of keys
        # to get a nested value, here you use a set of keys to set a nested
        # value.
        #
        # @param args [Array<Symbol, String>] an array of arguments: the last
        #   one is the message to add (String), while the beginning of the array
        #   is made of keys to reach the attribute.
        #
        # @raise [ArgumentError] when try to add a message for a key that is
        #   already filled with incompatible message type.
        #   This usually happens with nested attributes: if you have a `:book`
        #   schema and the input doesn't include data for `:book`, the messages
        #   will be `["is missing"]`. In that case you can't add an error for a
        #   key nested under `:book`.
        #
        # @since 1.1.0
        #
        # @example Basic usage
        #   require "hanami/action"
        #
        #   class MyAction < Hanami::Action
        #     params do
        #       required(:book).schema do
        #         required(:isbn).filled(:str?)
        #       end
        #     end
        #
        #     def handle(request, response)
        #       # 1. Don't try to save the record if the params aren't valid
        #       return unless request.params.valid?
        #
        #       BookRepository.new.create(request.params[:book])
        #     rescue Hanami::Model::UniqueConstraintViolationError
        #       # 2. Add an error in case the record wasn't unique
        #       request.params.errors.add(:book, :isbn, "is not unique")
        #     end
        #   end
        #
        # @example Invalid argument
        #   require "hanami/action"
        #
        #   class MyAction < Hanami::Action
        #     params do
        #       required(:book).schema do
        #         required(:title).filled(:str?)
        #       end
        #     end
        #
        #     def handle(request, *)
        #       puts request.params.to_h   # => {}
        #       puts request.params.valid? # => false
        #       puts request.params.error_messages # => ["Book is missing"]
        #       puts request.params.errors         # => {:book=>["is missing"]}
        #
        #       request.params.errors.add(:book, :isbn, "is not unique") # => ArgumentError
        #     end
        #   end
        def add(*args)
          *keys, key, error = args
          _nested_attribute(keys, key) << error
        rescue TypeError
          raise ArgumentError.new("Can't add #{args.map(&:inspect).join(', ')} to #{inspect}")
        end

        private

        # @since 1.1.0
        # @api private
        def _nested_attribute(keys, key)
          if keys.empty?
            self
          else
            keys.inject(self) { |result, k| result[k] ||= {} }
            dig(*keys)
          end[key] ||= []
        end
      end

      # @attr_reader env [Hash] the Rack env
      #
      # @since 0.7.0
      # @api private
      attr_reader :env

      # @attr_reader raw [Hash] the raw params from the request
      #
      # @since 0.7.0
      # @api private
      attr_reader :raw

      # Returns structured error messages
      #
      # @return [Hash]
      #
      # @since 0.7.0
      #
      # @example
      #   params.errors
      #     # => {
      #            :email=>["is missing", "is in invalid format"],
      #            :name=>["is missing"],
      #            :tos=>["is missing"],
      #            :age=>["is missing"],
      #            :address=>["is missing"]
      #          }
      attr_reader :errors

      # Initialize the params and freeze them.
      #
      # @param env [Hash] a Rack env or an hash of params.
      #
      # @return [Params]
      #
      # @since 0.1.0
      # @api private
      def initialize(env:, contract: nil)
        @env = env

        # Without PATH_INFO (URL path from a server) or rack.input (request body), the env has no
        # Rack-sourced data for us to parse as params; it's likely a bare hash passed to
        # `Action#call` for convenience in tests. In this case, treat the env itself as the params.
        if env.key?(PATH_INFO) || env.key?(RACK_INPUT)
          @raw_sources = _extract_sources
          @raw = _merge_sources(@raw_sources)
        else
          @raw_sources = EMPTY_SOURCES
          @raw = env
        end

        # Holds the params from each source with symbol keys. Each is set only when first read, so
        # keep this unfrozen after the params are frozen.
        @sources = Sources.new

        raw_symbolized = _symbolize(raw)

        if contract
          validation = contract.call(raw_symbolized)
          @params = validation.to_h
          @errors = Errors.new(validation.errors.to_h)
        else
          @params = raw_symbolized
          @errors = Errors.new
        end

        freeze
      end

      # Returns the value for the given params key.
      #
      # @param key [Symbol] the key
      #
      # @return [Object,nil] the associated value, if found
      #
      # @since 0.7.0
      # @api public
      def [](key)
        @params[key]
      end

      # Returns an value associated with the given params key.
      #
      # You can access nested attributes by listing all the keys in the path. This uses the same key
      # path semantics as `Hash#dig`.
      #
      # @param keys [Array<Symbol,Integer>] the key
      #
      # @return [Object,NilClass] return the associated value, if found
      #
      # @example
      #   require "hanami/action"
      #
      #   module Deliveries
      #     class Create < Hanami::Action
      #       def handle(request, *)
      #         request.params.get(:customer_name)     # => "Luca"
      #         request.params.get(:uknown)            # => nil
      #
      #         request.params.get(:address, :city)    # => "Rome"
      #         request.params.get(:address, :unknown) # => nil
      #
      #         request.params.get(:tags, 0)           # => "foo"
      #         request.params.get(:tags, 1)           # => "bar"
      #         request.params.get(:tags, 999)         # => nil
      #
      #         request.params.get(nil)                # => nil
      #       end
      #     end
      #   end
      #
      # @since 0.7.0
      # @api public
      def get(*keys)
        @params.dig(*keys)
      end

      # This is for compatibility with Hanami::Helpers::FormHelper::Values
      #
      # @api private
      # @since 0.8.0
      alias_method :dig, :get

      # Returns flat collection of full error messages
      #
      # @return [Array]
      #
      # @since 0.7.0
      #
      # @example
      #   params.error_messages
      #     # => [
      #            "Email is missing",
      #            "Email is in invalid format",
      #            "Name is missing",
      #            "Tos is missing",
      #            "Age is missing",
      #            "Address is missing"
      #          ]
      def error_messages(error_set = errors)
        error_set.each_with_object([]) do |(key, messages), result|
          k = Utils::String.titleize(key)

          msgs = if messages.is_a?(::Hash)
                   error_messages(messages)
                 else
                   messages.map { |message| "#{k} #{message}" }
                 end

          result.concat(msgs)
        end
      end

      # Returns true if no validation errors are found,
      # false otherwise.
      #
      # @return [TrueClass, FalseClass]
      #
      # @since 0.7.0
      #
      # @example
      #   params.valid? # => true
      def valid?
        errors.empty?
      end

      # Iterates over the params.
      #
      # Calls the given block with each param key-value pair; returns the full hash of params.
      #
      # @yieldparam key [Symbol]
      # @yieldparam value [Object]
      #
      # @return [to_h]
      #
      # @since 0.7.1
      # @api public
      def each(&blk)
        to_h.each(&blk)
      end

      # Serialize validated params to Hash
      #
      # @return [::Hash]
      #
      # @since 0.3.0
      def to_h
        @params
      end
      alias_method :to_hash, :to_h

      # Returns the params from the request path, with symbol keys.
      #
      # These are the raw params given by the router, before any validation.
      #
      # Requires Hanami Router v3.1 or later, which gives path params in `router.path_params`. With
      # an earlier version, or without Hanami Router, this returns an empty Hash.
      #
      # @example
      #   # Route: patch "/books/:id"
      #   # Request: PATCH /books/1?id=2
      #   request.params.path # => {id: "1"}
      #
      # @return [Hash] the frozen params
      #
      # @since 3.1.0
      # @api public
      def path
        @sources.path ||= _symbolize(@raw_sources.path).freeze
      end

      # Returns the params from the query string, with symbol keys.
      #
      # These are the raw params, before any validation.
      #
      # @example
      #   # Request: PATCH /books/1?page=2
      #   request.params.query # => {page: "2"}
      #
      # @return [Hash] the frozen params
      #
      # @since 3.1.0
      # @api public
      def query
        @sources.query ||= _symbolize(@raw_sources.query).freeze
      end

      # Returns the params from the request body, with symbol keys.
      #
      # These are the raw params, before any validation. They come from a form body, or from a body
      # parsed by the action's or the router's body parser (such as JSON). A parsed body that is
      # not a Hash (such as a JSON array) is returned under the `:_` key.
      #
      # @example
      #   # Request: PATCH /books/1, with the JSON body {"title": "Dune"}
      #   request.params.body # => {title: "Dune"}
      #
      # @return [Hash] the frozen params
      #
      # @since 3.1.0
      # @api public
      def body
        @sources.body ||= _symbolize(@raw_sources.body).freeze
      end

      # Pattern-matching support
      #
      # @return [::Hash]
      #
      # @since 2.0.2
      def deconstruct_keys(*)
        to_hash
      end

      private

      # Returns the raw params from each source, as given by Rack and the router.
      def _extract_sources
        Sources.new(
          path: env[ROUTER_PATH_PARAMS],
          query: _query_params,
          body: env.fetch(ACTION_BODY_PARAMS) { _form_params }
        ).freeze
      rescue *RACK_PARSING_ERRORS => exception
        raise ParamsParsingError, exception.message
      end

      # Returns the params from all the sources, merged in order of precedence.
      def _merge_sources(sources)
        result = {}

        # Merge from lowest to highest precedence: query string, then body, then path params.
        #
        # Hanami Router also copies the query string and form body into router params (with the
        # query string taking precedence), and middleware may add its own params there. Merge
        # these first, so the query string and body below override them in the right order.
        _merge_params(result, env[ROUTER_PARAMS])
        _merge_params(result, sources.query)
        _merge_params(result, sources.body)
        _merge_path_params(result, sources.path || _legacy_router_path_params)

        result
      end

      # Returns the params from the query string, or nil if there is no query string.
      def _query_params
        query_string = env[::Rack::QUERY_STRING]
        return if query_string.nil? || query_string.empty?

        _rack_request.GET
      end

      # Returns the params from a form-urlencoded or multipart body, or nil if there is no such
      # body.
      #
      # Other bodies (such as JSON) are parsed by BodyParser, which sets ACTION_BODY_PARAMS.
      def _form_params
        return unless env.key?(RACK_INPUT) && _form_content_type?(env[CONTENT_TYPE])

        _rack_request.POST
      end

      # Media types are case-insensitive, so this matches any case.
      def _form_content_type?(content_type)
        content_type ? FORM_CONTENT_TYPE.match?(content_type) : false
      end

      # Returns a Rack request for parsing the query string and form body.
      def _rack_request
        @_rack_request ||= ::Rack::Request.new(env)
      end

      # Returns the path params when a Hanami Router version before v3.1 is in use, which do not set
      # `router.path_params`.
      #
      # These earlier versions only give path params mixed with query string and form params in
      # `router.params`, so we cannot detect them exactly. Instead, keep the behaviour as of
      # hanami-action 3.0.3: treat every string value in `router.params` as a path param.
      #
      # Path params are always strings, so this catches all of them. And since we merge these after
      # the body, a body param cannot override a path param. The cost is that this also catches
      # query string and form params with string values, so these get precedence over the body too.
      #
      # TODO: Remove when we can safely drop support for hanami-router 3.0.
      def _legacy_router_path_params
        env[ROUTER_PARAMS]&.select { |_key, value| value.is_a?(String) }
      end

      # Returns the params with symbol keys, or the shared empty params if there are none.
      #
      # Rack accepts keys that are not valid UTF-8, but they cannot become symbols. In this case,
      # raise {ParamsParsingError}.
      def _symbolize(raw)
        return EMPTY_PARAMS if raw.nil? || raw.empty?

        Utils::Hash.deep_symbolize(raw)
      rescue EncodingError => exception
        raise ParamsParsingError, exception.message
      end

      # Query string, form body, and body params have String keys, while router params have Symbol
      # keys. Hanami Router also copies query and form params into the router params, so the same
      # param is often present under both keys. Both must hold the value merged last, or a path
      # param would not override a query or body param of the same name wherever it is read.
      def _merge_params(result, params)
        params&.each { |key, value| _merge_param(result, key, value) }
      end

      # Merges the path params into the result.
      #
      # An optional segment that does not match (such as `:format` in `/books/:id(.:format)` for
      # `/books/1`) gives a nil path param. Skip these, since they have no value to protect, and
      # would otherwise erase a body or query string param of the same name.
      def _merge_path_params(result, path_params)
        path_params&.each { |key, value| _merge_param(result, key, value) unless value.nil? }
      end

      def _merge_param(result, key, value)
        case key
        when Symbol
          result[key.name] = value if result.key?(key.name)
        when String
          result[key.to_sym] = value if key.valid_encoding? && result.key?(key.to_sym)
        end

        result[key] = value
      end
    end
  end
end

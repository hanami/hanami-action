# frozen_string_literal: true

require "hanami/middleware/body_parser"

RSpec.describe "Param sources" do
  let(:action) do
    Class.new(Hanami::Action) do
      config.formats.accept :html, :json

      def handle(req, res)
        res.body = {
          path: req.params.path,
          query: req.params.query,
          body: req.params.body
        }.inspect
      end
    end.new
  end

  let(:routes) do
    current_action = action

    Hanami::Router.new do
      get "/painters/:id", to: current_action
      patch "/painters/:id", to: current_action
    end
  end

  let(:app) { Rack::MockRequest.new(routes) }

  it "separates path, query and form body params" do
    response = app.request(
      "PATCH",
      "/painters/23?id=1&page=2",
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: "id=42&name=Klimt"
    )

    expect(response.body).to eq(
      {path: {id: "23"}, query: {id: "1", page: "2"}, body: {id: "42", name: "Klimt"}}.inspect
    )
  end

  it "has a JSON body as body params" do
    response = app.request("PATCH", "/painters/23?id=1", "CONTENT_TYPE" => "application/json", input: {id: "42"}.to_json)

    expect(response.body).to eq({path: {id: "23"}, query: {id: "1"}, body: {id: "42"}}.inspect)
  end

  it "has a form body as body params when the content type is not lowercase" do
    response = app.request(
      "PATCH",
      "/painters/23",
      "CONTENT_TYPE" => "Application/X-WWW-Form-Urlencoded",
      input: "id=42"
    )

    expect(response.body).to eq({path: {id: "23"}, query: {}, body: {id: "42"}}.inspect)
  end

  it "has a JSON body that is not a Hash under the :_ key" do
    response = app.request("PATCH", "/painters/23", "CONTENT_TYPE" => "application/json", input: %w[a b].to_json)

    expect(response.body).to eq({path: {id: "23"}, query: {}, body: {_: %w[a b]}}.inspect)
  end

  it "has empty query and body params for a plain request" do
    response = app.get("/painters/23")

    expect(response.body).to eq({path: {id: "23"}, query: {}, body: {}}.inspect)
  end

  it "has frozen params from each source, with or without values" do
    action = Class.new(Hanami::Action) do
      def handle(req, res)
        res.body = [req.params.path, req.params.query, req.params.body].map(&:frozen?).inspect
      end
    end.new

    response = Rack::MockRequest.new(Hanami::Router.new { get "/painters/:id", to: action }).get("/painters/23")

    expect(response.body).to eq [true, true, true].inspect
  end

  it "has the raw params from each source, before validation" do
    action = Class.new(Hanami::Action) do
      params do
        required(:id).filled(:integer)
      end

      def handle(req, res)
        res.body = [req.params[:id], req.params.path].inspect
      end
    end.new

    response = Rack::MockRequest.new(Hanami::Router.new { get "/painters/:id", to: action }).get("/painters/23")

    expect(response.body).to eq [23, {id: "23"}].inspect
  end

  it "has empty params from each source when the params cannot be parsed" do
    action = Class.new(Hanami::Action) do
      config.handle_exception Hanami::Action::ParamsParsingError => :handle_parse_error

      def handle_parse_error(req, res, _exception)
        res.status = 422
        res.body = [req.params.path, req.params.query, req.params.body].inspect
      end
    end.new

    response = Rack::MockRequest.new(action).get("/painters?a=1&a[b]=2")

    expect(response.body).to eq [{}, {}, {}].inspect
  end

  context "with a body parsed by the router" do
    let(:app) do
      router = routes
      Rack::MockRequest.new(
        Rack::Builder.new do
          use Hanami::Middleware::BodyParser, :json
          run router
        end.to_app
      )
    end

    it "has the parsed body as body params" do
      response = app.request("PATCH", "/painters/23", "CONTENT_TYPE" => "application/json", input: {id: "42"}.to_json)

      expect(response.body).to eq({path: {id: "23"}, query: {}, body: {id: "42"}}.inspect)
    end
  end

  context "without a router" do
    let(:app) { Rack::MockRequest.new(action) }

    it "has empty path params" do
      response = app.get("/painters/23?page=2")

      expect(response.body).to eq({path: {}, query: {page: "2"}, body: {}}.inspect)
    end
  end
end

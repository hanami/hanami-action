# frozen_string_literal: true

require "hanami/middleware/body_parser"

RSpec.describe "Route params precedence" do
  let(:action) do
    Class.new(Hanami::Action) do
      def handle(req, res)
        res.body = [req.params[:id], *req.params.raw.values_at("id", :id)].inspect
      end
    end.new
  end

  let(:routes) do
    current_action = action

    Hanami::Router.new do
      patch "/painters", to: current_action
      patch "/painters/:id", to: current_action
      patch "/files/*id", to: current_action
      scope "galleries/:id" do
        patch "/painters", to: current_action
      end
    end
  end

  # The body is given only in the route params, under Symbol keys, so a String "id" is in the raw
  # params only when the query string has one.
  let(:body_only) { ["23", nil, "23"].inspect }

  # In 2.3, request bodies are parsed by Hanami Router's body parser middleware, which puts the
  # body params into the route params, rather than by the action itself.
  let(:app) do
    router = routes
    Rack::MockRequest.new(
      Rack::Builder.new do
        use Hanami::Middleware::BodyParser, [:json, :form]
        run router
      end.to_app
    )
  end

  def patch_json(path, body)
    app.request("PATCH", path, "CONTENT_TYPE" => "application/json", input: body.to_json)
  end

  it "gives route params precedence over the same param in the query string" do
    expect(patch_json("/painters/23?id=42", {}).body).to eq %w[23 23 23].inspect
  end

  it "gives route params precedence over a JSON body" do
    expect(patch_json("/painters/23", {id: "42"}).body).to eq body_only
  end

  it "gives route params precedence over a body giving the param as a Hash or an Array" do
    expect(patch_json("/painters/23", {id: {value: "42"}}).body).to eq body_only
    expect(patch_json("/painters/23", {id: ["42"]}).body).to eq body_only
  end

  it "gives route params precedence over a body when the query string repeats the route param" do
    expect(patch_json("/painters/23?id=23", {id: "42"}).body).to eq %w[23 23 23].inspect
  end

  it "gives globbed route params precedence over a body" do
    expect(patch_json("/files/23", {id: "42"}).body).to eq body_only
  end

  it "gives route params from a scope precedence over a body" do
    expect(patch_json("/galleries/23/painters", {id: "42"}).body).to eq body_only
  end

  it "gives a flat query string param precedence over the same param in a body" do
    expect(patch_json("/painters?id=23", {id: "42"}).body).to eq %w[23 23 23].inspect
  end
end

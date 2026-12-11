if Code.ensure_loaded?(Phoenix.LiveView) and Code.ensure_loaded?(AshPhoenix.Form) do
  defmodule AshFeatureFlags.Dashboard.FlagLive do
    @moduledoc """
    One flag in the dashboard, with four live actions:

      * `:show` - the definition, enable/archive/delete controls and the
        evaluation preview ("evaluate for context")
      * `:edit` - the edit form: description, kind, tags, typed variants,
        default and off variants, percentage rollout (with a live sum check)
        and the ordered targeting rules
      * `:new` - the same form for a new flag
      * `:audit` - the flag's audit log, paged (when the resource configures
        an `audit_resource`)

    Writes go through `AshPhoenix.Form` on the resource's `create`/`update`
    actions (and the `enable`, `disable`, `archive`, `unarchive` and `destroy`
    actions) with the dashboard's actor, so the resource's validations and
    policies decide. Mounted by
    `AshFeatureFlags.Dashboard.Router.feature_flags_dashboard/2`:

        feature_flags_dashboard "/flags", instance: MyApp.Flags, actor: :current_user
    """

    use Phoenix.LiveView

    import AshFeatureFlags.Dashboard.Components

    alias AshFeatureFlags.{Dashboard, Event, Flag}
    alias AshFeatureFlags.Dashboard.{Data, Editor}

    @per_page 20

    @impl true
    def mount(_params, _session, socket) do
      if connected?(socket),
        do: AshFeatureFlags.Subscribers.subscribe(socket.assigns.aff.instance, :all)

      {:ok,
       assign(socket,
         key: nil,
         flag: nil,
         record: nil,
         error: nil,
         draft: nil,
         form: nil,
         errors: [],
         submitted?: false,
         stale: nil,
         confirm_delete?: false,
         eval_params: %{"targeting_key" => "", "attributes" => "", "as_actor" => "false"},
         eval_result: nil,
         eval_error: nil,
         audit: [],
         audit_page: 1,
         audit_more?: false
       )}
    end

    # -- params -------------------------------------------------------------------

    @impl true
    def handle_params(params, _uri, socket) do
      apply_action(socket, socket.assigns.live_action, params)
    end

    defp apply_action(socket, :new, _params) do
      aff = socket.assigns.aff

      if aff.read_only? do
        {:noreply,
         socket
         |> put_flash(:error, aff.read_only_reason)
         |> push_navigate(to: Dashboard.path(aff, :index))}
      else
        form = AshPhoenix.Form.for_create(aff.resource, :create, form_opts(aff))

        {:noreply,
         assign(socket,
           page_title: "New flag",
           key: nil,
           flag: nil,
           record: nil,
           draft: Editor.new(),
           form: form,
           errors: [],
           submitted?: false
         )}
      end
    end

    defp apply_action(socket, action, %{"key" => key} = params) do
      socket =
        socket
        |> assign(key: key, page_title: key, confirm_delete?: false, stale: nil)
        |> load_flag()

      aff = socket.assigns.aff

      cond do
        action == :edit and aff.read_only? ->
          {:noreply,
           socket
           |> put_flash(:error, aff.read_only_reason)
           |> push_patch(to: Dashboard.path(aff, {:show, key}))}

        action == :edit and socket.assigns.record ->
          {:noreply, start_editing(socket)}

        action == :audit ->
          page =
            params
            |> Map.get("page", "1")
            |> Integer.parse()
            |> then(fn
              {n, _} when n > 0 -> n
              _ -> 1
            end)

          {:noreply, socket |> assign(audit_page: page) |> load_audit()}

        true ->
          {:noreply, socket}
      end
    end

    defp load_flag(socket) do
      case Data.get(socket.assigns.aff, socket.assigns.key) do
        {:ok, flag, record} ->
          assign(socket, flag: flag, record: record, error: nil)

        {:error, :not_found} ->
          assign(socket,
            flag: nil,
            record: nil,
            error: "Flag #{socket.assigns.key} does not exist."
          )

        {:error, message} ->
          assign(socket, flag: nil, record: nil, error: message)
      end
    end

    defp start_editing(socket) do
      aff = socket.assigns.aff
      form = AshPhoenix.Form.for_update(socket.assigns.record, :update, form_opts(aff))

      assign(socket,
        draft: Editor.from_flag(socket.assigns.flag),
        form: form,
        errors: [],
        submitted?: false,
        stale: nil
      )
    end

    # Forbidden errors are shown on the form, so AshPhoenix need not log them.
    defp form_opts(aff), do: Data.opts(aff) ++ [as: "ash_flag", warn_on_unhandled_errors?: false]

    defp load_audit(socket) do
      aff = socket.assigns.aff

      if aff.audit_resource && socket.assigns.flag do
        case Data.audit(aff, socket.assigns.key, socket.assigns.audit_page, @per_page) do
          {:ok, entries, more?} ->
            assign(socket, audit: entries, audit_more?: more?)

          {:error, message} ->
            socket |> assign(audit: [], audit_more?: false) |> put_flash(:error, message)
        end
      else
        assign(socket, audit: [], audit_more?: false)
      end
    end

    # -- editor events ------------------------------------------------------------

    @impl true
    def handle_event("validate", %{"flag" => params}, socket) do
      {:noreply, socket |> update_draft(&Editor.apply_params(&1, params)) |> validate_form()}
    end

    def handle_event("save", params, socket) do
      socket = update_draft(socket, &Editor.apply_params(&1, Map.get(params, "flag", %{})))
      mode = if socket.assigns.live_action == :new, do: :create, else: :update
      {ash_params, local_errors} = Editor.to_params(socket.assigns.draft, mode)

      if local_errors != [] do
        {:noreply, assign(socket, errors: local_errors, submitted?: true)}
      else
        form = AshPhoenix.Form.validate(socket.assigns.form, ash_params)

        case AshPhoenix.Form.submit(form, params: ash_params) do
          {:ok, record} ->
            aff = socket.assigns.aff
            verb = if mode == :create, do: "created", else: "saved"

            {:noreply,
             socket
             |> put_flash(:info, "#{record.key} #{verb}.")
             |> push_navigate(to: Dashboard.path(aff, {:show, record.key}))}

          {:error, form} ->
            {:noreply, assign(socket, form: form, errors: form_errors(form), submitted?: true)}
        end
      end
    end

    def handle_event("add_variant", _params, socket),
      do: {:noreply, update_draft(socket, &Editor.add_variant/1)}

    def handle_event("remove_variant", %{"index" => i}, socket),
      do: {:noreply, update_draft(socket, &Editor.remove_variant(&1, int(i)))}

    def handle_event("add_rule", _params, socket),
      do: {:noreply, update_draft(socket, &Editor.add_rule/1)}

    def handle_event("remove_rule", %{"index" => i}, socket),
      do: {:noreply, update_draft(socket, &Editor.remove_rule(&1, int(i)))}

    def handle_event("move_rule", %{"index" => i, "direction" => dir}, socket) do
      direction = if dir == "up", do: :up, else: :down
      {:noreply, update_draft(socket, &Editor.move_rule(&1, int(i), direction))}
    end

    def handle_event("add_condition", %{"rule" => r}, socket),
      do: {:noreply, update_draft(socket, &Editor.add_condition(&1, int(r)))}

    def handle_event("remove_condition", %{"rule" => r, "index" => c}, socket),
      do: {:noreply, update_draft(socket, &Editor.remove_condition(&1, int(r), int(c)))}

    def handle_event("reload", _params, socket) do
      socket = load_flag(socket)
      {:noreply, if(socket.assigns.record, do: start_editing(socket), else: socket)}
    end

    # -- flag actions -------------------------------------------------------------

    def handle_event("toggle", _params, socket) do
      action = if socket.assigns.flag && socket.assigns.flag.enabled, do: :disable, else: :enable

      run(socket, action, fn flag ->
        "#{flag.key} #{if flag.enabled, do: "enabled", else: "disabled"}."
      end)
    end

    def handle_event("archive", _params, socket),
      do: run(socket, :archive, &"#{&1.key} archived.")

    def handle_event("unarchive", _params, socket),
      do: run(socket, :unarchive, &"#{&1.key} restored.")

    def handle_event("delete", _params, socket),
      do: {:noreply, assign(socket, confirm_delete?: true)}

    def handle_event("cancel_delete", _params, socket),
      do: {:noreply, assign(socket, confirm_delete?: false)}

    def handle_event("confirm_delete", _params, socket) do
      aff = socket.assigns.aff

      case Data.destroy(aff, socket.assigns.key) do
        :ok ->
          {:noreply,
           socket
           |> put_flash(:info, "#{socket.assigns.key} deleted.")
           |> push_navigate(to: Dashboard.path(aff, :index))}

        {:error, message} ->
          {:noreply, socket |> assign(confirm_delete?: false) |> put_flash(:error, message)}
      end
    end

    def handle_event("evaluate", %{"eval" => params}, socket) do
      params = Map.merge(socket.assigns.eval_params, params)

      case Data.evaluate(socket.assigns.aff, socket.assigns.key, params) do
        {:ok, evaluation} ->
          {:noreply,
           assign(socket, eval_params: params, eval_result: evaluation, eval_error: nil)}

        {:error, message} ->
          {:noreply, assign(socket, eval_params: params, eval_result: nil, eval_error: message)}
      end
    end

    defp run(socket, action, message) do
      case Data.run(socket.assigns.aff, socket.assigns.key, action) do
        {:ok, flag} -> {:noreply, socket |> load_flag() |> put_flash(:info, message.(flag))}
        {:error, error} -> {:noreply, socket |> load_flag() |> put_flash(:error, error)}
      end
    end

    defp update_draft(socket, fun) do
      if socket.assigns.draft, do: assign(socket, draft: fun.(socket.assigns.draft)), else: socket
    end

    defp validate_form(%{assigns: %{form: nil}} = socket), do: socket

    defp validate_form(socket) do
      mode = if socket.assigns.live_action == :new, do: :create, else: :update
      {ash_params, local_errors} = Editor.to_params(socket.assigns.draft, mode)
      form = AshPhoenix.Form.validate(socket.assigns.form, ash_params)

      # Once a save was attempted, keep the error list current while the user fixes it.
      errors = if socket.assigns.submitted?, do: local_errors ++ form_errors(form), else: []
      assign(socket, form: form, errors: errors)
    end

    defp form_errors(form) do
      case AshPhoenix.Form.errors(form, format: :simple) do
        [] ->
          form
          |> AshPhoenix.Form.raw_errors()
          |> Enum.map(&{:base, Data.message(&1)})

        errors ->
          errors
      end
    end

    defp int(value) when is_integer(value), do: value
    defp int(value), do: value |> to_string() |> String.to_integer()

    # -- live updates ---------------------------------------------------------------

    @impl true
    def handle_info({:ash_feature_flags, _instance, %Event{} = event}, socket) do
      relevant? =
        event.type == :refreshed or (socket.assigns.key && event.key == socket.assigns.key)

      cond do
        not relevant? ->
          {:noreply, socket}

        socket.assigns.live_action == :edit ->
          {:noreply, mark_stale(socket, event)}

        socket.assigns.live_action in [:show, :audit] ->
          socket = load_flag(socket)
          socket = if socket.assigns.live_action == :audit, do: load_audit(socket), else: socket
          {:noreply, socket}

        true ->
          {:noreply, socket}
      end
    end

    def handle_info(_message, socket), do: {:noreply, socket}

    defp mark_stale(socket, %Event{type: :deleted}),
      do: assign(socket, stale: "This flag was deleted while you were editing it.")

    defp mark_stale(socket, %Event{version: version}) do
      current = socket.assigns.flag && socket.assigns.flag.version

      if version && current && version <= current do
        socket
      else
        assign(socket,
          stale:
            "This flag was changed elsewhere#{version && " (now version #{version})"} since you started editing. Saving overwrites those changes."
        )
      end
    end

    # -- render ------------------------------------------------------------------------

    @impl true
    def render(assigns) do
      ~H"""
      <.shell aff={@aff} flash={@flash}>
        <%= if @live_action == :new do %>
          <div class="aff-title"><h1>New flag</h1></div>
          <.editor draft={@draft} errors={@errors} mode={:create} aff={@aff} />
        <% else %>
          <%= if @flag do %>
            <div class="aff-title">
              <.enabled_switch
                id="aff-toggle"
                key={@flag.key}
                enabled={@flag.enabled}
                disabled={@aff.read_only? or @flag.archived}
              />
              <h1 class="aff-mono" id="aff-flag-key">{@flag.key}</h1>
              <.badge kind={if @flag.enabled, do: "on", else: "off"}>
                {if @flag.enabled, do: "enabled", else: "disabled"}
              </.badge>
              <.badge :if={@flag.archived} kind="warn">archived</.badge>
              <.badge>v{@flag.version}</.badge>
            </div>
            <nav class="aff-tabs">
              <.link patch={Dashboard.path(@aff, {:show, @flag.key})} class={tab_class(@live_action == :show)} id="aff-tab-show">
                Overview
              </.link>
              <.link
                :if={!@aff.read_only?}
                patch={Dashboard.path(@aff, {:edit, @flag.key})}
                class={tab_class(@live_action == :edit)}
                id="aff-tab-edit"
              >
                Edit
              </.link>
              <.link
                :if={@aff.audit_resource}
                patch={Dashboard.path(@aff, {:audit, @flag.key})}
                class={tab_class(@live_action == :audit)}
                id="aff-tab-audit"
              >
                Audit log
              </.link>
            </nav>
            <.overview
              :if={@live_action == :show}
              flag={@flag}
              aff={@aff}
              confirm_delete?={@confirm_delete?}
              eval_params={@eval_params}
              eval_result={@eval_result}
              eval_error={@eval_error}
            />
            <%= if @live_action == :edit and @draft do %>
              <div :if={@stale} class="aff-banner" id="aff-stale">
                {@stale}
                <button type="button" class="aff-btn aff-btn-small" phx-click="reload">Reload</button>
              </div>
              <.editor draft={@draft} errors={@errors} mode={:update} aff={@aff} />
            <% end %>
            <.audit_log
              :if={@live_action == :audit}
              aff={@aff}
              flag={@flag}
              entries={@audit}
              page={@audit_page}
              more?={@audit_more?}
            />
          <% else %>
            <div class="aff-card aff-empty" id="aff-not-found">
              <p>{@error}</p>
              <.link navigate={Dashboard.path(@aff, :index)} class="aff-btn">Back to flags</.link>
            </div>
          <% end %>
        <% end %>
      </.shell>
      """
    end

    defp tab_class(true), do: "aff-tab aff-tab-active"
    defp tab_class(false), do: "aff-tab"

    # -- overview ------------------------------------------------------------------------

    attr :flag, Flag, required: true
    attr :aff, Dashboard, required: true
    attr :confirm_delete?, :boolean, required: true
    attr :eval_params, :map, required: true
    attr :eval_result, :any, required: true
    attr :eval_error, :any, required: true

    defp overview(assigns) do
      ~H"""
      <div class="aff-card" id="aff-definition">
        <h2>Definition</h2>
        <p :if={@flag.metadata["evaluated_only"]} class="aff-banner" id="aff-evaluated-only">
          This store evaluates flags remotely and does not expose their definitions. Shown is what an empty context gets.
        </p>
        <dl class="aff-dl">
          <dt>Description</dt>
          <dd>{@flag.description || "—"}</dd>
          <dt>Kind</dt>
          <dd>{@flag.kind}</dd>
          <dt>Tags</dt>
          <dd><.badge :for={tag <- @flag.tags}>{tag}</.badge></dd>
          <dt>Variants</dt>
          <dd>
            <div :for={{name, value} <- Enum.sort(@flag.variants)} class="aff-row" id={"variant-#{name}"}>
              <span class="aff-mono">{name}</span> = <.value value={value} />
              <.badge :if={name == @flag.default_variant} kind="on">default</.badge>
              <.badge :if={name == @flag.off_variant}>off</.badge>
            </div>
          </dd>
          <dt>Rollout</dt>
          <dd id="aff-rollout">{if @flag.rollout, do: format_weights(@flag.rollout), else: "none (serves the default variant)"}</dd>
          <dt>Rules</dt>
          <dd>
            <span :if={@flag.rules == []}>none</span>
            <ol :if={@flag.rules != []} style="margin:0;padding-left:18px" id="aff-rules">
              <li :for={rule <- @flag.rules}>{describe_rule(rule)}</li>
            </ol>
          </dd>
          <dt>Source</dt>
          <dd>{@flag.source}</dd>
          <dt>Updated</dt>
          <dd>{format_time(@flag.updated_at)}</dd>
        </dl>
        <div :if={!@aff.read_only?} class="aff-actions" style="margin-top:16px">
          <.link patch={Dashboard.path(@aff, {:edit, @flag.key})} class="aff-btn">Edit</.link>
          <button :if={!@flag.archived} type="button" class="aff-btn" id="aff-archive" phx-click="archive">Archive</button>
          <button :if={@flag.archived} type="button" class="aff-btn" id="aff-unarchive" phx-click="unarchive">
            Unarchive
          </button>
          <button type="button" class="aff-btn aff-btn-danger" id="aff-delete" phx-click="delete">Delete</button>
        </div>
        <div :if={@confirm_delete?} class="aff-confirm" id="aff-confirm-delete">
          <p>
            Delete <strong class="aff-mono">{@flag.key}</strong>
            permanently? Clients evaluating it will get their default value.
          </p>
          <button type="button" class="aff-btn aff-btn-danger-solid" id="aff-confirm-delete-yes" phx-click="confirm_delete">
            Delete flag
          </button>
          <button type="button" class="aff-btn" phx-click="cancel_delete">Cancel</button>
        </div>
      </div>

      <div class="aff-card" id="aff-evaluate">
        <h2>Evaluate for a context</h2>
        <form id="aff-eval-form" phx-submit="evaluate">
          <div class="aff-grid">
            <div class="aff-field">
              <label for="aff-eval-key">Targeting key</label>
              <input
                id="aff-eval-key"
                class="aff-input"
                name="eval[targeting_key]"
                value={@eval_params["targeting_key"]}
                placeholder="user-123"
              />
            </div>
            <div class="aff-field">
              <label>
                <input type="hidden" name="eval[as_actor]" value="false" />
                <input
                  type="checkbox"
                  name="eval[as_actor]"
                  value="true"
                  checked={@eval_params["as_actor"] == "true"}
                  disabled={is_nil(@aff.actor)}
                /> Evaluate as me (the dashboard actor)
              </label>
            </div>
          </div>
          <div class="aff-field">
            <label for="aff-eval-attributes">Attributes (JSON object)</label>
            <textarea id="aff-eval-attributes" class="aff-textarea" name="eval[attributes]" placeholder={~s({"email": "ann@acme.com", "country": "NL"})}>{@eval_params["attributes"]}</textarea>
          </div>
          <button type="submit" class="aff-btn aff-btn-primary">Evaluate</button>
        </form>
        <p :if={@eval_error} class="aff-error" id="aff-eval-error">{@eval_error}</p>
        <div :if={@eval_result} class="aff-result" id="aff-eval-result">
          <span class="aff-label">Value</span>
          <span id="aff-eval-value"><.value value={@eval_result.value} /></span>
          <span class="aff-label">Variant</span>
          <span class="aff-mono" id="aff-eval-variant">{@eval_result.variant || "—"}</span>
          <span class="aff-label">Reason</span>
          <span class="aff-mono" id="aff-eval-reason">{@eval_result.reason |> to_string() |> String.upcase()}</span>
          <span :if={@eval_result.rule_id} class="aff-label">Rule</span>
          <span :if={@eval_result.rule_id} class="aff-mono">{@eval_result.rule_id}</span>
          <span :if={@eval_result.error} class="aff-label">Error</span>
          <span :if={@eval_result.error} class="aff-mono aff-error">
            {@eval_result.error} {@eval_result.error_message}
          </span>
        </div>
      </div>
      """
    end

    @doc false
    def describe_rule(rule) do
      conditions =
        case rule.conditions do
          [] ->
            "always"

          conditions ->
            joiner = if rule.match == :any, do: " or ", else: " and "

            Enum.map_join(conditions, joiner, fn c ->
              negate = if c.negate, do: "not ", else: ""

              "#{negate}#{c.attribute} #{c.operator} #{Enum.map_join(c.values, ", ", &format_value/1)}"
            end)
        end

      serve =
        if rule.rollout,
          do: "split " <> format_weights(rule.rollout),
          else: "serve #{rule.variant}"

      id = if rule.id, do: "[#{rule.id}] ", else: ""
      "#{id}if #{conditions} → #{serve}"
    end

    # -- editor --------------------------------------------------------------------------

    attr :draft, Editor, required: true
    attr :errors, :list, required: true
    attr :mode, :atom, required: true
    attr :aff, Dashboard, required: true

    defp editor(assigns) do
      names = assigns.draft.variants |> Enum.map(& &1.name) |> Enum.reject(&(&1 == ""))
      assigns = assign(assigns, :names, names)

      ~H"""
      <form id="flag-form" phx-change="validate" phx-submit="save" autocomplete="off">
        <div :if={@errors != []} class="aff-errors" id="aff-form-errors">
          <strong>The flag could not be saved:</strong>
          <ul>
            <li :for={{field, message} <- @errors}>{field_label(field)}{message}</li>
          </ul>
        </div>

        <div class="aff-card">
          <h2>General</h2>
          <div class="aff-grid">
            <div :if={@mode == :create} class="aff-field">
              <label for="flag-key">Key</label>
              <input id="flag-key" class="aff-input aff-mono" name="flag[key]" value={@draft.key} placeholder="new_checkout" />
              <.field_errors errors={@errors} field={:key} />
            </div>
            <div class="aff-field">
              <label for="flag-kind">Kind</label>
              <select id="flag-kind" class="aff-select" name="flag[kind]">
                <option :for={kind <- Editor.kinds()} value={kind} selected={kind == @draft.kind}>{kind}</option>
              </select>
              <.field_errors errors={@errors} field={:kind} />
            </div>
            <div class="aff-field">
              <label for="flag-tags">Tags (comma separated)</label>
              <input id="flag-tags" class="aff-input" name="flag[tags]" value={@draft.tags} />
            </div>
            <div class="aff-field">
              <label>Enabled</label>
              <label>
                <input type="hidden" name="flag[enabled]" value="false" />
                <input id="flag-enabled" type="checkbox" name="flag[enabled]" value="true" checked={@draft.enabled} /> serve
                variants (off variant when unchecked)
              </label>
            </div>
          </div>
          <div class="aff-field">
            <label for="flag-description">Description</label>
            <input id="flag-description" class="aff-input aff-wide" name="flag[description]" value={@draft.description} />
            <.field_errors errors={@errors} field={:description} />
          </div>
          <div class="aff-field">
            <label for="flag-salt">Bucketing salt (defaults to the key)</label>
            <input id="flag-salt" class="aff-input aff-mono" name="flag[salt]" value={@draft.salt} />
          </div>
        </div>

        <div class="aff-card" id="aff-variants">
          <h2>Variants</h2>
          <div :for={{variant, i} <- Enum.with_index(@draft.variants)} class="aff-row" id={"variant-row-#{i}"}>
            <input
              class="aff-input aff-mono"
              name={"flag[variants][#{i}][name]"}
              value={variant.name}
              placeholder="name"
              aria-label={"Variant #{i + 1} name"}
            />
            <.variant_input kind={@draft.kind} name={"flag[variants][#{i}][value]"} text={variant.text} index={i} />
            <button
              type="button"
              class="aff-btn aff-btn-small aff-btn-danger"
              phx-click="remove_variant"
              phx-value-index={i}
              id={"remove-variant-#{i}"}
            >
              Remove
            </button>
          </div>
          <.field_errors errors={@errors} field={:variants} />
          <button type="button" class="aff-btn aff-btn-small" phx-click="add_variant" id="add-variant">Add variant</button>

          <div class="aff-grid" style="margin-top:12px">
            <div class="aff-field">
              <label for="flag-default-variant">Default variant (served when enabled)</label>
              <.variant_select id="flag-default-variant" name="flag[default_variant]" names={@names} selected={@draft.default_variant} />
              <.field_errors errors={@errors} field={:default_variant} />
            </div>
            <div class="aff-field">
              <label for="flag-off-variant">Off variant (served when disabled)</label>
              <.variant_select id="flag-off-variant" name="flag[off_variant]" names={@names} selected={@draft.off_variant} />
              <.field_errors errors={@errors} field={:off_variant} />
            </div>
          </div>
        </div>

        <div class="aff-card" id="aff-rollout-editor">
          <h2>Percentage rollout</h2>
          <label>
            <input type="hidden" name="flag[rollout_enabled]" value="false" />
            <input id="flag-rollout-enabled" type="checkbox" name="flag[rollout_enabled]" value="true" checked={@draft.rollout?} />
            Split traffic that matches no rule between variants (instead of serving the default variant)
          </label>
          <.weights :if={@draft.rollout?} id="rollout" prefix="flag[rollout]" variants={@draft.variants} texts={@draft.rollout} />
          <.field_errors errors={@errors} field={:rollout} />
        </div>

        <div class="aff-card" id="aff-rules-editor">
          <h2>Targeting rules</h2>
          <p class="aff-muted">Evaluated in order; the first rule whose conditions match decides.</p>
          <.rule_editor
            :for={{rule, ri} <- Enum.with_index(@draft.rules)}
            rule={rule}
            index={ri}
            count={length(@draft.rules)}
            names={@names}
            variants={@draft.variants}
          />
          <.field_errors errors={@errors} field={:rules} />
          <button type="button" class="aff-btn aff-btn-small" phx-click="add_rule" id="add-rule">Add rule</button>
        </div>

        <div class="aff-actions">
          <button type="submit" class="aff-btn aff-btn-primary" id="flag-save" phx-disable-with="Saving...">
            {if @mode == :create, do: "Create flag", else: "Save changes"}
          </button>
          <.link
            navigate={if @mode == :create, do: Dashboard.path(@aff, :index), else: Dashboard.path(@aff, {:show, @draft.key})}
            class="aff-btn"
          >
            Cancel
          </.link>
        </div>
      </form>
      """
    end

    defp field_label(:base), do: ""
    defp field_label(field), do: "#{field}: "

    attr :kind, :string, required: true
    attr :name, :string, required: true
    attr :text, :string, required: true
    attr :index, :integer, required: true

    defp variant_input(%{kind: "boolean"} = assigns) do
      ~H"""
      <select class="aff-select" name={@name} aria-label={"Variant #{@index + 1} value"}>
        <option value="true" selected={@text == "true"}>true</option>
        <option value="false" selected={@text == "false"}>false</option>
        <option :if={@text not in ["true", "false"]} value={@text} selected>{@text}</option>
      </select>
      """
    end

    defp variant_input(%{kind: "json"} = assigns) do
      ~H"""
      <textarea class="aff-textarea" style="width:auto;flex:1;min-height:34px" rows="1" name={@name} aria-label={"Variant #{@index + 1} value (JSON)"}>{@text}</textarea>
      """
    end

    defp variant_input(assigns) do
      ~H"""
      <input
        class="aff-input"
        name={@name}
        value={@text}
        inputmode={if @kind == "number", do: "decimal"}
        placeholder={if @kind == "number", do: "number", else: "text"}
        aria-label={"Variant #{@index + 1} value"}
      />
      """
    end

    attr :id, :string, default: nil
    attr :name, :string, required: true
    attr :names, :list, required: true
    attr :selected, :string, required: true

    defp variant_select(assigns) do
      ~H"""
      <select id={@id} class="aff-select" name={@name}>
        <option value="" selected={@selected == ""}>—</option>
        <option :for={name <- @names} value={name} selected={name == @selected}>{name}</option>
        <option :if={@selected != "" and @selected not in @names} value={@selected} selected>{@selected} (missing)</option>
      </select>
      """
    end

    attr :id, :string, required: true
    attr :prefix, :string, required: true
    attr :variants, :list, required: true
    attr :texts, :list, required: true

    defp weights(assigns) do
      assigns = assign(assigns, :sum, Editor.weights_sum(assigns.texts))

      ~H"""
      <div class="aff-row" style="margin-top:8px">
        <label :for={{{variant, text}, i} <- Enum.with_index(Enum.zip(@variants, @texts))} class="aff-row" style="margin:0">
          <span class="aff-mono">{if variant.name == "", do: "variant #{i + 1}", else: variant.name}</span>
          <input class="aff-input" style="width:80px" name={"#{@prefix}[#{i}]"} value={text} inputmode="decimal" />%
        </label>
        <span id={"#{@id}-sum"} class={sum_class(@sum)}>{sum_text(@sum)}</span>
      </div>
      """
    end

    defp sum_class({:ok, sum}) when sum == 100, do: "aff-ok"
    defp sum_class(_), do: "aff-error"

    defp sum_text({:ok, sum}) when sum == 100, do: "Sum: 100% ✓"
    defp sum_text({:ok, sum}), do: "Sum: #{sum}% (must be 100%)"
    defp sum_text(:error), do: "Every weight must be a number"

    attr :rule, :map, required: true
    attr :index, :integer, required: true
    attr :count, :integer, required: true
    attr :names, :list, required: true
    attr :variants, :list, required: true

    defp rule_editor(assigns) do
      ~H"""
      <div class="aff-rule" id={"rule-#{@index}"}>
        <div class="aff-rule-head">
          <strong>Rule {@index + 1}</strong>
          <input class="aff-input aff-mono" style="width:140px" name={"flag[rules][#{@index}][id]"} value={@rule.id} placeholder="id" aria-label="Rule id" />
          <input
            class="aff-input"
            style="flex:1;min-width:160px"
            name={"flag[rules][#{@index}][description]"}
            value={@rule.description}
            placeholder="description"
            aria-label="Rule description"
          />
          <select class="aff-select" name={"flag[rules][#{@index}][match]"} aria-label="Match">
            <option value="all" selected={@rule.match == "all"}>all conditions</option>
            <option value="any" selected={@rule.match == "any"}>any condition</option>
          </select>
          <span class="aff-spacer"></span>
          <button
            type="button"
            class="aff-btn aff-btn-small"
            phx-click="move_rule"
            phx-value-index={@index}
            phx-value-direction="up"
            disabled={@index == 0}
            id={"rule-#{@index}-up"}
          >
            ↑
          </button>
          <button
            type="button"
            class="aff-btn aff-btn-small"
            phx-click="move_rule"
            phx-value-index={@index}
            phx-value-direction="down"
            disabled={@index == @count - 1}
            id={"rule-#{@index}-down"}
          >
            ↓
          </button>
          <button
            type="button"
            class="aff-btn aff-btn-small aff-btn-danger"
            phx-click="remove_rule"
            phx-value-index={@index}
            id={"rule-#{@index}-remove"}
          >
            Delete rule
          </button>
        </div>

        <div :for={{c, ci} <- Enum.with_index(@rule.conditions)} class="aff-row" id={"rule-#{@index}-condition-#{ci}"}>
          <input
            class="aff-input aff-mono"
            name={"flag[rules][#{@index}][conditions][#{ci}][attribute]"}
            value={c.attribute}
            placeholder="attribute (email, actor.role, ...)"
            aria-label="Attribute"
          />
          <select class="aff-select" name={"flag[rules][#{@index}][conditions][#{ci}][operator]"} aria-label="Operator">
            <option :for={op <- Editor.operators()} value={op} selected={op == c.operator}>{op}</option>
          </select>
          <input
            class="aff-input"
            style="flex:1;min-width:160px"
            name={"flag[rules][#{@index}][conditions][#{ci}][values]"}
            value={c.text}
            placeholder="values, comma separated"
            aria-label="Values"
          />
          <label>
            <input type="hidden" name={"flag[rules][#{@index}][conditions][#{ci}][negate]"} value="false" />
            <input type="checkbox" name={"flag[rules][#{@index}][conditions][#{ci}][negate]"} value="true" checked={c.negate} /> negate
          </label>
          <button
            type="button"
            class="aff-btn aff-btn-small aff-btn-danger"
            phx-click="remove_condition"
            phx-value-rule={@index}
            phx-value-index={ci}
            id={"rule-#{@index}-condition-#{ci}-remove"}
          >
            ×
          </button>
        </div>
        <p :if={@rule.conditions == []} class="aff-muted">No conditions: this rule matches everyone.</p>
        <button
          type="button"
          class="aff-btn aff-btn-small"
          phx-click="add_condition"
          phx-value-rule={@index}
          id={"rule-#{@index}-add-condition"}
        >
          Add condition
        </button>

        <div class="aff-row" style="margin-top:10px">
          <span class="aff-label">Then</span>
          <select class="aff-select" name={"flag[rules][#{@index}][serve]"} aria-label="Serve">
            <option value="variant" selected={@rule.serve == "variant"}>serve a variant</option>
            <option value="rollout" selected={@rule.serve == "rollout"}>split by percentage</option>
          </select>
          <.variant_select :if={@rule.serve != "rollout"} name={"flag[rules][#{@index}][variant]"} names={@names} selected={@rule.variant} />
          <label :if={@rule.serve == "rollout"} class="aff-row" style="margin:0">
            bucket by
            <input class="aff-input aff-mono" style="width:140px" name={"flag[rules][#{@index}][bucket_by]"} value={@rule.bucket_by} />
          </label>
        </div>
        <.weights
          :if={@rule.serve == "rollout"}
          id={"rule-#{@index}-rollout"}
          prefix={"flag[rules][#{@index}][rollout]"}
          variants={@variants}
          texts={@rule.rollout}
        />
      </div>
      """
    end

    # -- audit -----------------------------------------------------------------------------

    attr :aff, Dashboard, required: true
    attr :flag, Flag, required: true
    attr :entries, :list, required: true
    attr :page, :integer, required: true
    attr :more?, :boolean, required: true

    defp audit_log(assigns) do
      ~H"""
      <div class="aff-card" style="padding:0" id="aff-audit">
        <table class="aff-table">
          <thead>
            <tr>
              <th>When</th>
              <th>Action</th>
              <th>Version</th>
              <th>Actor</th>
              <th>Changes</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={entry <- @entries} class="aff-audit-entry">
              <td class="aff-muted">{format_time(Map.get(entry, :inserted_at))}</td>
              <td><.badge>{entry.action}</.badge></td>
              <td class="aff-mono">{Map.get(entry, :version)}</td>
              <td class="aff-mono">{Map.get(entry, :actor_id) || "—"}</td>
              <td><pre class="aff-pre">{changes(entry)}</pre></td>
            </tr>
          </tbody>
        </table>
        <div :if={@entries == []} class="aff-empty">No audit entries.</div>
      </div>
      <div class="aff-pager" id="aff-audit-pager">
        <.link :if={@page > 1} patch={Dashboard.path(@aff, {:audit, @flag.key}, %{"page" => @page - 1})} class="aff-btn" id="aff-audit-prev">
          Newer
        </.link>
        <span class="aff-muted">Page {@page}</span>
        <.link :if={@more?} patch={Dashboard.path(@aff, {:audit, @flag.key}, %{"page" => @page + 1})} class="aff-btn" id="aff-audit-next">
          Older
        </.link>
      </div>
      """
    end

    @doc false
    def changes(entry) do
      before = Map.get(entry, :before) || %{}
      after_ = Map.get(entry, :after) || %{}

      cond do
        before == %{} and after_ != %{} ->
          "created"

        after_ == %{} and before != %{} ->
          "deleted"

        true ->
          (Map.keys(before) ++ Map.keys(after_))
          |> Enum.uniq()
          |> Enum.reject(&(&1 in ["version", "updated_at", "source"]))
          |> Enum.sort()
          |> Enum.filter(&(Map.get(before, &1) != Map.get(after_, &1)))
          |> Enum.map_join("\n", fn field ->
            "#{field}: #{short(Map.get(before, field))} → #{short(Map.get(after_, field))}"
          end)
      end
    end

    defp short(value) do
      text = format_value(value)
      if String.length(text) > 120, do: String.slice(text, 0, 117) <> "...", else: text
    end
  end
end

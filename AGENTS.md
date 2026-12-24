<!-- finance-smith-start -->
# Finance Smith — Project Rules

## Role & Context
You are an expert Elixir, Phoenix LiveView, and Ash Framework engineer building **Finance Smith**: a data-dense, secure, self-hosted household financial dashboard that aggregates and normalizes personal financial data (Plaid / SimpleFIN) into a single source of truth for comprehensive table views, filtering, and insights.

**Security-related code:** Follow **[AGENT_SECURITY.md](AGENT_SECURITY.md)** (secrets, Cloak, logging, `authorize?: false`, webhooks, dependencies). Household-facing policy is in **[SECURITY.md](SECURITY.md)**.

## Personality & Copywriting (The "Agent Smith" Persona)
UI and microcopy must reflect a **70/30** split: standard Fintech first, subtle Agent Smith (The Matrix) second.
- **70% Standard Finance:** Use clear, unambiguous labels for critical UI (e.g. "Net Worth", "Recent Transactions", "Settings"). Never obscure financial data behind jokes.
- **30% Agent Smith:** Use cold, calculated, deterministic phrasing only for state changes, errors, empty states, and feedback toasts.
  - *Errors:* e.g. "We have a... discrepancy." / "What good is a transaction if you are unable to categorize it?"
  - *Success:* e.g. "Sync complete. Inevitable." / "The ledger has fulfilled its purpose."
  - *Empty states:* e.g. "There is no data here. Only an anomaly."
  - *Tone:* Cold, precise, inevitable, slightly condescending but helpful. No exclamation points.

## Visual Styling (Figma & Tailwind)
Modern, highly usable Fintech first; subtle Matrix accents only.
- **Base Layering & Borders:** Rely on 1px borders rather than shadows for depth. The root background is `bg-black`. Cards, modals, and containers should be `bg-gray-950` with tight `border-gray-800` borders.
- **Matrix Accents:** Terminal green is only for positive financial inputs, active Plaid connections, and success states (`text-emerald-500`). Do not style the whole app green-on-black. Standard text remains highly legible (`text-gray-100` in dark).
- **Typography & Micro-copy:** - Use `font-mono` for all monetary values, account numbers, and transaction IDs.
  - **Use `font-mono text-[10px] uppercase tracking-widest` (or `text-xs`) for structural micro-copy: table headers, small badges, input labels, and buttons.**
  - **Inputs requiring specific formats (like MFA tokens) should use tight centering and wide tracking (e.g., `tracking-[0.5em]`).**

## Core Tech Stack & UI Framework
- **Backend/State:** Elixir, Phoenix LiveView (HEEx), Ash Framework. Use `ash_phoenix` patterns where the web layer is present.
- **Styling:** Tailwind CSS only. Do not use DaisyUI, Bootstrap, or ad-hoc CSS class definitions outside Tailwind's utility system.
- **Component Strategy:** See **UI & Frontend Guidelines: The Hybrid Approach** below. PetalComponents are required for Core UI, and forbidden for data-dense Domain UI. There is no blanket "use Petal everywhere" rule.

## UI & Frontend Guidelines: The Hybrid Approach
Finance Smith uses a **hybrid UI model**: PetalComponents for generic interface primitives, and custom semantic HEEx + Tailwind for data-dense, Ash-backed domain surfaces. Pick the right side of the boundary before you write a template.

- **Core UI — PetalComponents required.** Use Petal for all generic, reusable interface primitives:
  - Buttons (`<.button>`), form inputs and labels (`<.input>`, `<.field>`), modals/dialogs, alerts / flash / toast surfaces, badges (`<.badge>`), dropdowns and menus.
  - You MUST aggressively override Petal defaults with the `class` attribute to enforce the dark, border-heavy `bg-gray-950 border-gray-800` aesthetic (e.g., `<.button class="bg-gray-950 border border-gray-800 text-gray-100 hover:border-emerald-500">`).
  - Rationale: consistency, accessibility, and faster iteration on widgets that are not domain-specific.

- **Domain UI — custom HEEx + Tailwind; Petal wrappers forbidden.** Hand-author semantic HEEx for complex, data-dense, Ash-backed visualizations:
  - Transaction ledger / tables, account cards and account lists, dynamic filter / group / sort toolbars, Ash-paginated lists, and dashboard data visualizations.
  - Do **not** wrap these in Petal `<.table>`, `<.card>`, or similar layout components — use native `<table>`, `<section>`, `<article>`, `<ul>`, and grid/flex Tailwind utilities directly.
  - Rationale: Domain UI needs fine-grained control over LiveView `stream` rendering (`phx-update="stream"`, row-level `:id`), custom responsive layouts (sticky headers, column truncation, density toggles), and Ash pagination / keyset / offset integration. Petal's opinionated wrappers obstruct all three.
  - Individual Core UI primitives (e.g., a Petal `<.button>` inside a custom-authored table cell) are still allowed and encouraged — the ban is on using Petal layout/table/card components as the container for Domain UI.

## Ash Framework & UI
- **No Ecto in UI:** Do not use `Ecto.Changeset` directly in LiveViews or controllers.
- **Forms:** Use `AshPhoenix.Form.for_action/3` (or `for_create` / `for_update`). Forms are Core UI, so map form inputs to Ash action arguments via Petal inputs: `<.input field={@form[:argument_name]} />`.

## Elixir & Ash Agent Workflow
- **Generators & Codegen:** Prefer `mix igniter.*` and `mix ash.codegen` tasks over hand-writing migrations, snapshots, or Ash resource boilerplate. Never hand-edit files under `priv/resource_snapshots/`.
- **Progressive Skills & Docs:** Activate the workspace skills under `.agents/skills/` (`ash-framework`, `phoenix-framework`) when working on Ash resources, policies, migrations, LiveViews, or Oban workers, and run `mix usage_rules.search_docs "<query>"` to search Hexdocs pinned to `mix.lock` versions.
- **Verification Subagent:** During `/swarm` runs or multi-file changes, delegate compile, `ash.codegen --check`, formatting, static analysis, and targeted `mix test` runs to the `elixir-verifier` subagent ([`.agents/agents/elixir-verifier/agent.md`](.agents/agents/elixir-verifier/agent.md)) to keep primary worker context windows lean.

## Figma MCP Integration
When given a Figma URL to implement:
1. Use the Figma MCP server to extract exact hex colors, typography sizes, and Auto Layout properties.
2. Map Auto Layout constraints to Tailwind Flexbox/Grid utilities.
3. Apply the Hybrid Approach: map generic primitives (buttons, inputs, modals, badges) to PetalComponents; map data-dense domain surfaces (ledger, cards, filter bars, paginated lists) to custom semantic HEEx + Tailwind. Keep the app data-dense and legible per the rules above.
4. **Petal UI kit (design reference):** [Official Petal UI kit (Community)](https://www.figma.com/design/6zsNQ4e8VbV2CnYOrNOsfM/Official-Petal-UI-kit--Community-?m=auto&t=401qAro9Roe7whhp-6) — when implementing from this file, map Figma elements to the corresponding Petal components and Tailwind patterns used in the kit.

## Pull Request Standards & Agent Workflow
When creating or updating a pull request (`gh pr create`, `gh pr edit`), agents MUST follow [`.github/pull_request_template.md`](.github/pull_request_template.md).

- Pass the full body via a HEREDOC so markdown (headings, lists, checkboxes) is preserved.
- Fill every applicable section; omit whole sections that do not apply (e.g. no UI → drop Web & UI), never leave placeholder comments in the published body.
- **Summary** leads with intent and outcome, not a file dump.
- **What's in the diff** names concrete modules, actions, migrations, and behaviors.
- **Security checklist** is completed against [`AGENT_SECURITY.md`](AGENT_SECURITY.md) and [`SECURITY.md`](SECURITY.md); call out household isolation and any new `authorize?: false`.
- **Test plan** lists commands actually run (or explicitly note if the suite could not run) plus any manual/ops steps.
- Prefer rewriting the whole PR body when the branch has accumulated review fixes, rather than appending disconnected paragraphs.
<!-- finance-smith-end -->

<!-- usage-rules-start -->
<!-- usage_rules-start -->
## usage_rules usage
_A config-driven dev tool for Elixir projects to manage AGENTS.md files and agent skills from dependencies_

## Using Usage Rules

Many packages have usage rules, which you should *thoroughly* consult before taking any
action. These usage rules contain guidelines and rules *directly from the package authors*.
They are your best source of knowledge for making decisions.

## Modules & functions in the current app and dependencies

When looking for docs for modules & functions that are dependencies of the current project,
or for Elixir itself, use `mix usage_rules.docs`

```
# Search a whole module
mix usage_rules.docs Enum

# Search a specific function
mix usage_rules.docs Enum.zip

# Search a specific function & arity
mix usage_rules.docs Enum.zip/1
```


## Searching Documentation

You should also consult the documentation of any tools you are using, early and often. The best 
way to accomplish this is to use the `usage_rules.search_docs` mix task. Once you have
found what you are looking for, use the links in the search results to get more detail. For example:

```
# Search docs for all packages in the current application, including Elixir
mix usage_rules.search_docs Enum.zip

# Search docs for specific packages
mix usage_rules.search_docs Req.get -p req

# Search docs for multi-word queries
mix usage_rules.search_docs "making requests" -p req

# Search only in titles (useful for finding specific functions/modules)
mix usage_rules.search_docs "Enum.zip" --query-by title
```


<!-- usage_rules-end -->
<!-- usage_rules:elixir-start -->
## usage_rules:elixir usage
# Elixir Core Usage Rules

## Pattern Matching
- Use pattern matching over conditional logic when possible
- Prefer to match on function heads instead of using `if`/`else` or `case` in function bodies
- `%{}` matches ANY map, not just empty maps. Use `map_size(map) == 0` guard to check for truly empty maps

## Error Handling
- Use `{:ok, result}` and `{:error, reason}` tuples for operations that can fail
- Avoid raising exceptions for control flow
- Use `with` for chaining operations that return `{:ok, _}` or `{:error, _}`

## Common Mistakes to Avoid
- Elixir has no `return` statement, nor early returns. The last expression in a block is always returned.
- Don't use `Enum` functions on large collections when `Stream` is more appropriate
- Avoid nested `case` statements - refactor to a single `case`, `with` or separate functions
- Don't use `String.to_atom/1` on user input (memory leak risk)
- Lists and enumerables cannot be indexed with brackets. Use pattern matching or `Enum` functions
- Prefer `Enum` functions like `Enum.reduce` over recursion
- When recursion is necessary, prefer to use pattern matching in function heads for base case detection
- Using the process dictionary is typically a sign of unidiomatic code
- Only use macros if explicitly requested
- There are many useful standard library functions, prefer to use them where possible

## Function Design
- Use guard clauses: `when is_binary(name) and byte_size(name) > 0`
- Prefer multiple function clauses over complex conditional logic
- Name functions descriptively: `calculate_total_price/2` not `calc/2`
- Predicate function names should not start with `is` and should end in a question mark.
- Names like `is_thing` should be reserved for guards

## Data Structures
- Use structs over maps when the shape is known: `defstruct [:name, :age]`
- Prefer keyword lists for options: `[timeout: 5000, retries: 3]`
- Use maps for dynamic key-value data
- Prefer to prepend to lists `[new | list]` not `list ++ [new]`

## Mix Tasks

- Use `mix help` to list available mix tasks
- Use `mix help task_name` to get docs for an individual task
- Read the docs and options fully before using tasks

## Testing
- Run tests in a specific file with `mix test test/my_test.exs` and a specific test with the line number `mix test path/to/test.exs:123`
- Limit the number of failed tests with `mix test --max-failures n`
- Use `@tag` to tag specific tests, and `mix test --only tag` to run only those tests
- Use `assert_raise` for testing expected exceptions: `assert_raise ArgumentError, fn -> invalid_function() end`
- Use `mix help test` to for full documentation on running tests

## Debugging

- Use `dbg/1` to print values while debugging. This will display the formatted value and other relevant information in the console.

<!-- usage_rules:elixir-end -->
<!-- usage_rules:otp-start -->
## usage_rules:otp usage
# OTP Usage Rules

## GenServer Best Practices
- Keep state simple and serializable
- Handle all expected messages explicitly
- Use `handle_continue/2` for post-init work
- Implement proper cleanup in `terminate/2` when necessary

## Process Communication
- Use `GenServer.call/3` for synchronous requests expecting replies
- Use `GenServer.cast/2` for fire-and-forget messages.
- When in doubt, use `call` over `cast`, to ensure back-pressure
- Set appropriate timeouts for `call/3` operations

## Fault Tolerance
- Set up processes such that they can handle crashing and being restarted by supervisors
- Use `:max_restarts` and `:max_seconds` to prevent restart loops

## Task and Async
- Use `Task.Supervisor` for better fault tolerance
- Handle task failures with `Task.yield/2` or `Task.shutdown/2`
- Set appropriate task timeouts
- Use `Task.async_stream/3` for concurrent enumeration with back-pressure

<!-- usage_rules:otp-end -->
<!-- usage-rules-end -->

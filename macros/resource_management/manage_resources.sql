{% macro manage_resources(resource_type, show_drift=true, reconcile_drift=false) %}
  {#
    Core macro for managing one resource type in dbt.

    Builds a plan of actions (create / update / delete / no_change) by comparing
    the desired config against the actual warehouse state, then:
      - logs the drift        (when show_drift)
      - applies the actions    (when reconcile_drift), in dependency order

    Deletion is orphan-based: a resource is only dropped if the warehouse
    reports it as dbt-drift-managed (see managed_marker) and it no longer
    appears in config. Objects created outside dbt-drift are never touched.

    A resource whose SQL names a resource of another type (a masking policy
    calling a UDF) needs both planned together: use manage_all_resources.

    Args:
      resource_type:   Type of resource to manage (e.g. 'udf')
      show_drift:      Log the planned actions
      reconcile_drift: Apply the planned actions

    Returns:
      A list of action dicts: {resource_type, name, action, config}

    Usage:
      dbt run-operation dbt_drift.manage_resources --args '{resource_type: udf}'
  #}

  {% set actions = dbt_drift.plan_resources(resource_type) %}
  {% if show_drift %}
    {% do dbt_drift.report_drift(resource_type, actions) %}
  {% endif %}
  {% if reconcile_drift %}
    {% do dbt_drift.apply_actions(actions) %}
  {% endif %}
  {{ return(actions) }}

{% endmacro %}


{% macro manage_all_resources(show_drift=true, reconcile_drift=false) %}
  {#
    Plan every configured resource type, report each, then apply the whole plan in
    dependency order (order_actions), so a resource is created after anything its
    SQL names whatever type either is.

    Returns:
      A list of action dicts across every type: {resource_type, name, action, config}
  #}

  {% set resources = var('dbt_drift', {}).get('resources', {}) %}
  {% set all_actions = [] %}
  {% for resource_type in resources.keys() %}
    {{ log("Processing resource type: " ~ resource_type, info=true) }}
    {% set actions = dbt_drift.plan_resources(resource_type) %}
    {% if show_drift %}
      {% do dbt_drift.report_drift(resource_type, actions) %}
    {% endif %}
    {% do all_actions.extend(actions) %}
  {% endfor %}

  {% if reconcile_drift %}
    {% do dbt_drift.apply_actions(all_actions) %}
  {% endif %}
  {{ return(all_actions) }}

{% endmacro %}


{% macro plan_resources(resource_type) %}
  {# The plan for one resource type: create / update / no_change per configured resource, delete per managed orphan. #}

  {% set desired = dbt_drift.load_resource_configs(resource_type) %}
  {% set actions = [] %}
  {% set configured_names = [] %}

  {% for resource in desired %}
    {% do configured_names.append(resource.name | lower) %}

    {% set current_state = dbt_drift.read_resource(resource_type, resource) %}
    {% set desired_state = dbt_drift.normalize_resource(resource_type, resource) %}

    {% if current_state is none %}
      {% do actions.append({'resource_type': resource_type, 'name': resource.name, 'action': 'create', 'config': resource}) %}
    {% elif dbt_drift.needs_update(current_state, desired_state) %}
      {% do actions.append({'resource_type': resource_type, 'name': resource.name, 'action': 'update', 'config': resource}) %}
    {% else %}
      {% do actions.append({'resource_type': resource_type, 'name': resource.name, 'action': 'no_change', 'config': resource}) %}
    {% endif %}
  {% endfor %}

  {# Deletes need a list_{type} macro; without one orphans are left alone #}
  {% set managed = dbt_drift.list_resource(resource_type) %}
  {% if managed is not none %}
    {% for obj in managed %}
      {% if obj.name | lower not in configured_names %}
        {% do actions.append({'resource_type': resource_type, 'name': obj.name, 'action': 'delete', 'config': obj}) %}
      {% endif %}
    {% endfor %}
  {% endif %}

  {{ return(actions) }}

{% endmacro %}


{% macro report_drift(resource_type, actions) %}
  {% set reported = namespace(n=0) %}
  {% for action in actions %}
    {% if action.action != 'no_change' %}
      {% set reported.n = reported.n + 1 %}
      {{ log("  [drift] " ~ action.action ~ " " ~ resource_type ~ " " ~ action.name, info=true) }}
    {% endif %}
  {% endfor %}
  {% if reported.n == 0 %}
    {{ log("  no drift for " ~ resource_type, info=true) }}
  {% endif %}
{% endmacro %}


{% macro apply_actions(actions) %}
  {#
    Apply planned actions in dependency order (order_actions). A listed orphan
    carries only its identity, so when more than one is deleted each is read first
    for the SQL that orders them.
  #}

  {% set deletes = namespace(n=0) %}
  {% for action in actions %}
    {% if action.action == 'delete' %}
      {% set deletes.n = deletes.n + 1 %}
    {% endif %}
  {% endfor %}

  {% set planned = [] %}
  {% for action in actions %}
    {% if action.action == 'delete' and deletes.n > 1 and dbt_drift.resource_text(action.config) == '' %}
      {% set state = dbt_drift.read_resource(action.resource_type, action.config) %}
      {% set config = {} %}
      {% do config.update(action.config) %}
      {% if state is mapping %}
        {% for key in ['body', 'definition'] %}
          {% if state.get(key) is string %}
            {% do config.update({key: state.get(key)}) %}
          {% endif %}
        {% endfor %}
      {% endif %}
      {% do planned.append({'resource_type': action.resource_type, 'name': action.name, 'action': 'delete', 'config': config}) %}
    {% else %}
      {% do planned.append(action) %}
    {% endif %}
  {% endfor %}

  {% for action in dbt_drift.order_actions(planned) %}
    {% if action.action == 'create' %}
      {{ log("Creating " ~ action.resource_type ~ ": " ~ action.name, info=true) }}
      {% do dbt_drift.create_resource(action.resource_type, action.config) %}
    {% elif action.action == 'update' %}
      {{ log("Updating " ~ action.resource_type ~ ": " ~ action.name, info=true) }}
      {% do dbt_drift.update_resource(action.resource_type, action.config) %}
    {% elif action.action == 'delete' %}
      {{ log("Deleting " ~ action.resource_type ~ ": " ~ action.name, info=true) }}
      {% do dbt_drift.delete_resource(action.resource_type, action.config) %}
    {% endif %}
  {% endfor %}

{% endmacro %}

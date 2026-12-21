{% macro referenceable_types() %}
  {#
    Resource types another resource's SQL can name, mapped to whether a reference
    has to be a call. A function or procedure counts only as `name(`, so a column
    or a comment that happens to share its name adds no ordering.
  #}
  {{ return({'udf': true, 'stored_procedure': true, 'file_format': false}) }}
{% endmacro %}


{% macro resource_text(resource_config) %}
  {# The SQL a resource runs: a policy's body, or a function's or procedure's definition. #}
  {% set parts = [] %}
  {% if resource_config is mapping %}
    {% for key in ['body', 'definition'] %}
      {% set value = resource_config.get(key) %}
      {% if value is string %}
        {% do parts.append(value | lower) %}
      {% endif %}
    {% endfor %}
  {% endif %}
  {{ return(parts | join('\n')) }}
{% endmacro %}


{% macro references(text, resource_type, name) %}
  {#
    Whether `text` names the resource. The name has to start after a character that
    can't be part of an identifier, so a schema-qualified reference still counts
    and a longer name containing it doesn't.
  #}
  {% set callable = dbt_drift.referenceable_types().get(resource_type) %}
  {% if callable is none or not text %}
    {{ return(false) }}
  {% endif %}
  {% set ident = name | lower | replace('$', '\\$') %}
  {% set tail = '\\s*\\(' if callable else '([^a-z0-9_$]|$)' %}
  {{ return(modules.re.search('(^|[^a-z0-9_$])' ~ ident ~ tail, text) is not none) }}
{% endmacro %}


{% macro topological_order(actions) %}
  {#
    Order actions so each comes after every action whose resource its SQL names
    (Kahn's algorithm). Ties keep input order, so the result is deterministic.

    Returns {'ordered': [...], 'unplaced': [...]}: `unplaced` names every action a
    reference cycle kept out, and is empty when there is none.
  #}
  {% set deps = [] %}
  {% for action in actions %}
    {% set outer = loop.index0 %}
    {% set text = dbt_drift.resource_text(action.config) %}
    {% set mine = [] %}
    {% for other in actions %}
      {% if loop.index0 != outer and dbt_drift.references(text, other.resource_type, other.name) %}
        {% do mine.append(loop.index0) %}
      {% endif %}
    {% endfor %}
    {% do deps.append(mine) %}
  {% endfor %}

  {% set placed = [] %}
  {% set ordered = [] %}
  {% for _ in actions %}
    {% set pick = namespace(index=none) %}
    {% for action in actions %}
      {% set index = loop.index0 %}
      {% if pick.index is none and index not in placed %}
        {% set ready = namespace(ok=true) %}
        {% for dep in deps[index] %}
          {% if dep not in placed %}
            {% set ready.ok = false %}
          {% endif %}
        {% endfor %}
        {% if ready.ok %}
          {% set pick.index = index %}
        {% endif %}
      {% endif %}
    {% endfor %}
    {% if pick.index is not none %}
      {% do placed.append(pick.index) %}
      {% do ordered.append(actions[pick.index]) %}
    {% endif %}
  {% endfor %}

  {% set unplaced = [] %}
  {% for action in actions %}
    {% if loop.index0 not in placed %}
      {% do unplaced.append(action.resource_type ~ '.' ~ action.name) %}
    {% endif %}
  {% endfor %}
  {{ return({'ordered': ordered, 'unplaced': unplaced}) }}
{% endmacro %}


{% macro order_actions(actions) %}
  {#
    The order to apply a plan in: creates and updates after everything their SQL
    names, then deletes before everything whose SQL names them. Resource types come
    back from the vars in no dependable order (dbt-fusion sorts them by name), so
    without this a masking policy calling a UDF is created before the UDF exists.
    `no_change` actions run nothing and are left out.
  #}
  {% set applies = [] %}
  {% set deletes = [] %}
  {% for action in actions %}
    {% if action.action in ['create', 'update'] %}
      {% do applies.append(action) %}
    {% elif action.action == 'delete' %}
      {% do deletes.append(action) %}
    {% endif %}
  {% endfor %}

  {% set up = dbt_drift.topological_order(applies) %}
  {% set down = dbt_drift.topological_order(deletes) %}
  {% set unplaced = up.unplaced + down.unplaced %}
  {% if unplaced | length > 0 %}
    {{ exceptions.raise_compiler_error("dbt-drift: a reference cycle leaves no safe order for " ~ unplaced | join(', ') ~ ". Break the cycle in their SQL.") }}
  {% endif %}

  {{ return(up.ordered + (down.ordered | reverse | list)) }}
{% endmacro %}

{% macro order_test_action(resource_type, name, action, sql='', key='definition') %}
  {{ return({'resource_type': resource_type, 'name': name, 'action': action, 'config': {'name': name, key: sql}}) }}
{% endmacro %}


{% macro test_order_actions() %}
  {#
    Dependency ordering, checked without the warehouse. Raises on the first wrong order.

      dbt run-operation test_order_actions
  #}

  {% set cases = [
    ['a policy after the UDF it calls, that UDF after the one it calls; case, qualifier and a space before ( still count',
      [order_test_action('masking_policy', 'm', 'create', 'iff(SCH.F (1) = 2, val, null)', 'body'), order_test_action('udf', 'f', 'update', 'g(x) + 1'), order_test_action('udf', 'g', 'create', 'x')],
      ['g', 'f', 'm']],
    ['no_change runs nothing',
      [order_test_action('udf', 'n', 'no_change', 'x'), order_test_action('udf', 'g', 'create', 'x')],
      ['g']],
    ['a UDF named without a call adds no order',
      [order_test_action('masking_policy', 'p', 'create', 'iff(f is null, val, null)', 'body'), order_test_action('udf', 'f', 'create', 'x')],
      ['p', 'f']],
    ['a longer name containing the UDF name adds no order',
      [order_test_action('masking_policy', 'p', 'create', 'iff(ff(1) = 2, val, null)', 'body'), order_test_action('udf', 'f', 'create', 'x')],
      ['p', 'f']],
    ['a file format named as a word',
      [order_test_action('stored_procedure', 'load', 'create', "copy into t from @s file_format = (format_name = 'my_csv')"), order_test_action('file_format', 'my_csv', 'create')],
      ['my_csv', 'load']],
    ['a recursive UDF does not wait on itself',
      [order_test_action('udf', 'r', 'create', 'iff(x = 0, 0, r(x - 1))')],
      ['r']],
    ['deletes after creates, a policy deleted before the UDF it calls',
      [order_test_action('udf', 'g', 'delete', 'x'), order_test_action('masking_policy', 'm', 'delete', 'iff(g(1) = 2, val, null)', 'body'), order_test_action('udf', 'c', 'create', 'x')],
      ['c', 'm', 'g']],
  ] %}

  {% for description, actions, expected in cases %}
    {% set got = dbt_drift.order_actions(actions) | map(attribute='name') | list %}
    {% if got != expected %}
      {{ exceptions.raise_compiler_error("Ordering FAILED - " ~ description ~ ": expected " ~ expected | join(', ') ~ ", got " ~ got | join(', ')) }}
    {% endif %}
    {{ log("  PASS: " ~ description, info=true) }}
  {% endfor %}

  {% set cycle = dbt_drift.topological_order([order_test_action('udf', 'p', 'create', 'q(x)'), order_test_action('udf', 'q', 'create', 'p(x)'), order_test_action('udf', 'g', 'create', 'x')]) %}
  {% if cycle.unplaced != ['udf.p', 'udf.q'] or cycle.ordered | map(attribute='name') | list != ['g'] %}
    {{ exceptions.raise_compiler_error("Ordering FAILED - a cycle should leave p and q unplaced and g placed; got unplaced " ~ cycle.unplaced | join(', ')) }}
  {% endif %}
  {{ log("  PASS: a reference cycle is reported, not ordered", info=true) }}

{% endmacro %}

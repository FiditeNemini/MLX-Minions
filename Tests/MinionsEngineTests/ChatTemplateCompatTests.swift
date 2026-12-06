import MinionsEngine
import Testing

// D-132: Qwen4's chat template names a loop variable `call`, which Jinja2 allows but
// swift-jinja lexes as the `{% call %}` keyword everywhere ("Expected identifier but found call").
@Suite struct ChatTemplateCompatTests {
    @Test func renamesCallUsedAsAVariable() {
        let template = """
            {%- for call in message.get('tool_calls') or [] -%}
                {%- if call is mapping and call.get('id') is not none -%}
                    {%- set order.call_ids = order.call_ids + [call.id | string] -%}
                {%- endif -%}
            {%- endfor -%}
            {{ call }}
            """
        let fixed = ChatTemplateCompat.fixed(template)
        #expect(
            fixed == """
                {%- for call_ in message.get('tool_calls') or [] -%}
                    {%- if call_ is mapping and call_.get('id') is not none -%}
                        {%- set order.call_ids = order.call_ids + [call_.id | string] -%}
                    {%- endif -%}
                {%- endfor -%}
                {{ call_ }}
                """
        )
    }

    @Test func leavesStringsTextAttributesAndCallBlocksAlone() {
        let template = """
            You may call one or more functions. {{ 'call me' ~ x.call ~ "a call" }}
            {% call render(x) %}body{% endcall %}{%- call(item) list() -%}{%- endcall -%}
            {# a call in a comment #}{{ tool_call.name }}
            """
        #expect(ChatTemplateCompat.fixed(template) == nil)
    }

    @Test func dropsTojsonArgumentsSwiftJinjaRejects() {
        // D-138: Inkling 2's template; swift-jinja's tojson takes only indent and ensure_ascii.
        let template = """
            {{ (tc.arguments | tojson(separators=(",", ":"))) }}\
            {{ x | tojson(sort_keys=true, separators=(',', ':')) ~ ',"args":' }}{{ y | tojson(indent=2) }}
            """
        #expect(
            ChatTemplateCompat.fixed(template)
                == """
                {{ (tc.arguments | tojson) }}\
                {{ x | tojson ~ ',"args":' }}{{ y | tojson(indent=2) }}
                """
        )
    }

    @Test func noChangeGivesNil() {
        #expect(ChatTemplateCompat.fixed("{% for m in messages %}{{ m.content }}{% endfor %}") == nil)
    }
}

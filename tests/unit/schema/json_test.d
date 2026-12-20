/**
 * Schema System - JSON Serialization Tests
 * 
 * TDD: Tests for toJSON/fromJSON functionality
 */
module tests.unit.schema.json_test;

import unit_threaded;
import aurora.schema;

// Test 1: Simple struct to JSON
@("serialize simple struct to JSON")
unittest
{
    struct User {
        string name;
        int age;
    }
    
    User user = User("Alice", 30);
    string json = user.toJSON();
    
    // JSON field order is not guaranteed, so we verify by deserializing
    User deserialized = fromJSON!User(json);
    deserialized.name.shouldEqual("Alice");
    deserialized.age.shouldEqual(30);
}

// Test 2: JSON to struct (deserialization)
@("deserialize JSON to struct")
unittest
{
    struct User {
        string name;
        int age;
    }
    
    string json = `{"name":"Bob","age":25}`;
    User user = fromJSON!User(json);
    
    user.name.shouldEqual("Bob");
    user.age.shouldEqual(25);
}

// Test 3: Round-trip (serialize → deserialize)
@("JSON round-trip preserves data")
unittest
{
    struct User {
        string name;
        int age;
        bool active;
    }
    
    User original = User("Carol", 35, true);
    
    string json = original.toJSON();
    User deserialized = fromJSON!User(json);
    
    deserialized.name.shouldEqual(original.name);
    deserialized.age.shouldEqual(original.age);
    deserialized.active.shouldEqual(original.active);
}

// Test 4: Nested structs
@("serialize nested structs")
unittest
{
    struct Address {
        string city;
        int zipCode;
    }
    
    struct User {
        string name;
        Address address;
    }
    
    User user = User("Dave", Address("NYC", 10001));
    string json = user.toJSON();
    
    // Verify by round-trip (JSON field order not guaranteed)
    User deserialized = fromJSON!User(json);
    deserialized.name.shouldEqual("Dave");
    deserialized.address.city.shouldEqual("NYC");
    deserialized.address.zipCode.shouldEqual(10001);
}

// Test 5: Arrays
@("serialize arrays")
unittest
{
    struct User {
        string name;
        int[] scores;
    }
    
    User user = User("Eve", [95, 87, 92]);
    string json = user.toJSON();
    
    // Verify by round-trip
    User deserialized = fromJSON!User(json);
    deserialized.name.shouldEqual("Eve");
    deserialized.scores.shouldEqual([95, 87, 92]);
}

// Test 6: Malformed JSON throws exception
@("invalid JSON throws ParseException")
unittest  
{
    struct User {
        string name;
        int age;
    }
    
    string badJson = `{invalid json}`;
    
    fromJSON!User(badJson).shouldThrow!ParseException;
}

// Test 7: Type mismatch - string field with non-string value (fastjsond v1.0.2 JsonException)
@("tryString() returns error for non-string value")
unittest
{
    import aurora.schema.json : parseRaw, deserializeValue;
    
    // JSON with name field that should be string but is number
    string json = `{"name": 123}`;
    auto doc = parseRaw(json);
    
    // Should throw ParseException when trying to deserialize as string
    deserializeValue!string(doc.root["name"]).shouldThrow!ParseException;
}

// Test 8: Type mismatch - int field with non-int value
@("tryInt() returns error for non-int value")
unittest
{
    import aurora.schema.json : parseRaw, deserializeValue;
    
    // JSON with age field that should be int but is string
    string json = `{"age": "not-a-number"}`;
    auto doc = parseRaw(json);
    
    // Should throw ParseException when trying to deserialize as int
    deserializeValue!int(doc.root["age"]).shouldThrow!ParseException;
}

// Test 9: Type mismatch - bool field with non-bool value
@("tryBool() returns error for non-bool value")
unittest
{
    import aurora.schema.json : parseRaw, deserializeValue;
    
    // JSON with active field that should be bool but is string
    string json = `{"active": "yes"}`;
    auto doc = parseRaw(json);
    
    // Should throw ParseException when trying to deserialize as bool
    deserializeValue!bool(doc.root["active"]).shouldThrow!ParseException;
}

// Test 10: Type mismatch - nested struct with wrong type
@("type mismatch in nested struct throws ParseException")
unittest
{
    import aurora.schema.json : parseRaw, deserializeValue;
    
    // JSON with zipCode that should be int but is string
    string json = `{"city": "NYC", "zipCode": "10001"}`;
    auto doc = parseRaw(json);
    
    // Should throw ParseException when trying to deserialize zipCode as int
    deserializeValue!int(doc.root["zipCode"]).shouldThrow!ParseException;
}

@("typed decoding distinguishes missing members, invalid values and destination ranges")
unittest {
    struct Line { int count = 7; }
    struct Order { Line line; uint[] widths; }
    fromJSON!Line(`{"extra":42}`).count.shouldEqual(7);
    fromJSON!Order(`{"line":{"count":-2147483648},"widths":[0,4294967295]}`)
        .shouldEqual(Order(Line(int.min), [0u, uint.max]));
    fromJSON!int("2147483647").shouldEqual(int.max);
    fromJSON!long("9223372036854775807").shouldEqual(long.max);
    fromJSON!ulong("18446744073709551615").shouldEqual(ulong.max);
    foreach (input; [`{"count":"seven"}`, `{"count":null}`, `{"count":2147483648}`,
                     `{"count":-2147483649}`, `[]`, `null`])
        fromJSON!Line(input).shouldThrow!ParseException;
    foreach (input; [`{"line":false}`, `{"line":{"count":false}}`, `{"widths":{}}`,
                     `{"widths":false}`, `{"widths":[4294967296]}`, `{"widths":[-1]}`])
        fromJSON!Order(input).shouldThrow!ParseException;
    fromJSON!float("1e50").shouldThrow!ParseException;
    fromJSON!float("-1e50").shouldThrow!ParseException;
    fromJSON!float("1.25").shouldEqual(1.25f);
}
@("typed read-only text is owned, including elements nested in a struct")
unittest {
    import aurora.schema.json : deserializeValue, parseRaw;
    struct Labels { const(char)[] title; const(char)[][] tags; }
    auto doc = parseRaw(`{"title":"first","tags":["one"]}`);
    auto result = deserializeValue!Labels(doc.root);
    result.title.shouldEqual("first");
    result.tags[0].shouldEqual("one");
    // Establish independence while both owners are live.
    assert(result.title.ptr != doc.root["title"].getString.ptr);
    assert(result.tags[0].ptr != doc.root["tags"][0].getString.ptr);
}

@("typed arrays preserve order and reject a late incompatible element")
unittest {
    import aurora.schema.exceptions : ParseException;
    import aurora.schema.json : fromJSON;
    import std.algorithm.iteration : map;
    import std.array : join;
    import std.conv : to;
    import std.exception : assertThrown;
    import std.range : iota;

    assert(fromJSON!(int[])("[]") is null);
    auto values = iota(600).map!(v => (v - 7).to!string).join(",");
    auto actual = fromJSON!(int[])("[" ~ values ~ "]");
    assert(actual.length == 600);
    foreach (i, v; actual) assert(v == cast(int)i - 7);
    auto nested = fromJSON!(int[][])("[[],[2,1],[-3]]");
    assert(nested == [[], [2,1], [-3]]);
    assertThrown!ParseException(fromJSON!(int[])("[" ~ values ~ `, "no"]`));
}

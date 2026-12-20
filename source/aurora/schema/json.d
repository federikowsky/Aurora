/**
 * Aurora JSON Module - High-Performance JSON with fastjsond
 *
 * Uses fastjsond native API for parsing (zero-copy, SIMD-accelerated)
 * and custom serialization for struct → JSON conversion.
 *
 * Key features:
 * - FastjsonD-backed parsing; performance depends on the measured workload
 * - Zero-copy string access during parsing
 * - Thread-local parser for efficiency
 * - Compile-time struct serialization
 */
module aurora.schema.json;

import aurora.schema.exceptions;
import fastjsond;
import fastjsond.types : JsonError, errorMessage;  // For error messages
import std.traits;
import std.array : Appender, appender;
import std.conv : to;
import std.format : format;

// ═══════════════════════════════════════════════════════════════════════════════
// Thread-Local Parser (reused for efficiency)
// ═══════════════════════════════════════════════════════════════════════════════

// Use static storage for thread-local parser
private Parser _tlsParser;
private bool _tlsParserInitialized = false;

/// Get thread-local parser instance (creates on first use)
private ref Parser getParser() @trusted {
    if (!_tlsParserInitialized) {
        _tlsParser = Parser.create();
        _tlsParserInitialized = true;
    }
    return _tlsParser;
}

// ═══════════════════════════════════════════════════════════════════════════════
// Serialization (struct → JSON string)
// ═══════════════════════════════════════════════════════════════════════════════

/**
 * Serialize any D value to JSON string.
 *
 * Supports: structs, strings, numbers, bools, arrays, associative arrays, null.
 *
 * Example:
 * ---
 * struct User { string name; int age; }
 * auto user = User("Alice", 30);
 * string json = serialize(user);  // {"name":"Alice","age":30}
 * ---
 */
string serialize(T)(auto ref T value) {
    auto buf = appender!string;
    serializeImpl(buf, value);
    return buf[];
}

/// Serialize with pre-allocated buffer (for hot paths)
void serializeTo(T)(ref Appender!string buf, auto ref T value) {
    serializeImpl(buf, value);
}

private void serializeImpl(T)(ref Appender!string buf, auto ref T value) {
    static if (is(T == typeof(null))) {
        buf ~= "null";
    }
    else static if (is(T == bool)) {
        buf ~= value ? "true" : "false";
    }
    else static if (is(T == string) || is(T == const(char)[])) {
        serializeString(buf, value);
    }
    else static if (is(T == char)) {
        buf ~= '"';
        escapeChar(buf, value);
        buf ~= '"';
    }
    else static if (isIntegral!T) {
        buf ~= to!string(value);
    }
    else static if (isFloatingPoint!T) {
        if (value != value) {  // NaN
            buf ~= "null";
        } else if (value == T.infinity) {
            buf ~= "null";
        } else if (value == -T.infinity) {
            buf ~= "null";
        } else {
            buf ~= format("%.17g", value);
        }
    }
    else static if (is(T == struct)) {
        serializeStruct(buf, value);
    }
    else static if (is(T == class)) {
        if (value is null) {
            buf ~= "null";
        } else {
            serializeClass(buf, value);
        }
    }
    else static if (isArray!T && !is(T == string) && !is(T == const(char)[])) {
        serializeArray(buf, value);
    }
    else static if (isAssociativeArray!T) {
        serializeAA(buf, value);
    }
    else static if (is(T : E*, E)) {
        // Pointer
        if (value is null) {
            buf ~= "null";
        } else {
            serializeImpl(buf, *value);
        }
    }
    else {
        static assert(false, "Cannot serialize type: " ~ T.stringof);
    }
}

private void serializeString(ref Appender!string buf, const(char)[] s) {
    buf ~= '"';
    foreach (char c; s) {
        escapeChar(buf, c);
    }
    buf ~= '"';
}

private void escapeChar(ref Appender!string buf, char c) {
    switch (c) {
        case '"':  buf ~= `\"`; break;
        case '\\': buf ~= `\\`; break;
        case '\b': buf ~= `\b`; break;
        case '\f': buf ~= `\f`; break;
        case '\n': buf ~= `\n`; break;
        case '\r': buf ~= `\r`; break;
        case '\t': buf ~= `\t`; break;
        default:
            if (c < 0x20) {
                buf ~= format(`\u%04x`, cast(uint)c);
            } else {
                buf ~= c;
            }
    }
}

private void serializeStruct(T)(ref Appender!string buf, auto ref T value) {
    buf ~= '{';
    bool first = true;
    
    static foreach (fieldName; __traits(allMembers, T)) {{
        static if (__traits(compiles, __traits(getMember, value, fieldName)) &&
                   !isCallable!(__traits(getMember, T, fieldName)) &&
                   fieldName != "Monitor" &&
                   !fieldName.startsWith("__"))
        {
            if (!first) buf ~= ',';
            first = false;
            
            buf ~= '"';
            buf ~= fieldName;
            buf ~= `":`;
            serializeImpl(buf, __traits(getMember, value, fieldName));
        }
    }}
    
    buf ~= '}';
}

private void serializeClass(T)(ref Appender!string buf, T value) if (is(T == class)) {
    buf ~= '{';
    bool first = true;
    
    static foreach (fieldName; __traits(allMembers, T)) {{
        static if (__traits(compiles, __traits(getMember, value, fieldName)) &&
                   !isCallable!(__traits(getMember, T, fieldName)) &&
                   fieldName != "Monitor" &&
                   !fieldName.startsWith("__"))
        {
            if (!first) buf ~= ',';
            first = false;
            
            buf ~= '"';
            buf ~= fieldName;
            buf ~= `":`;
            serializeImpl(buf, __traits(getMember, value, fieldName));
        }
    }}
    
    buf ~= '}';
}

private void serializeArray(T)(ref Appender!string buf, T arr) {
    buf ~= '[';
    bool first = true;
    foreach (ref elem; arr) {
        if (!first) buf ~= ',';
        first = false;
        serializeImpl(buf, elem);
    }
    buf ~= ']';
}

private void serializeAA(T)(ref Appender!string buf, T aa) {
    buf ~= '{';
    bool first = true;
    foreach (key, ref val; aa) {
        if (!first) buf ~= ',';
        first = false;
        
        // Key must be string-like
        static if (is(typeof(key) == string) || is(typeof(key) == const(char)[])) {
            serializeString(buf, key);
        } else {
            buf ~= '"';
            buf ~= to!string(key);
            buf ~= '"';
        }
        buf ~= ':';
        serializeImpl(buf, val);
    }
    buf ~= '}';
}

private bool startsWith(string s, string prefix) {
    return s.length >= prefix.length && s[0 .. prefix.length] == prefix;
}

// ═══════════════════════════════════════════════════════════════════════════════
// Deserialization (JSON string → struct)
// ═══════════════════════════════════════════════════════════════════════════════

/**
 * Parse JSON and deserialize to struct.
 *
 * Missing members retain their D initializers; incompatible present values throw
 * ParseException. String fields in typed results own their text.
 *
 * Example:
 * ---
 * struct User { string name; int age; }
 * auto user = deserialize!User(`{"name":"Alice","age":30}`);
 * ---
 */
T deserialize(T)(const(char)[] jsonString) {
    auto doc = getParser().parse(jsonString);
    
    if (!doc.valid) {
        throw new ParseException("Failed to parse JSON: " ~ doc.errorMessage.idup);
    }
    
    return deserializeValue!T(doc.root);
}

/// Map a live Value to an owned typed result, including read-only string slices.
T deserializeValue(T)(Value val) {
    static if (is(T == struct)) {
        return deserializeStruct!T(val);
    }
    else static if (is(T == string) || is(T == const(char)[])) {
        auto result = val.tryString();
        if (!result.ok)
            throw new ParseException("Expected string: " ~ errorMessage(result.error).idup);
        // Typed results can outlive the Document. Raw Value access is the borrowing API.
        return result.value.idup;
    }
    else static if (is(T == bool)) {
        auto result = val.tryBool();
        if (!result.ok) {
            throw new ParseException("Expected boolean, got different type: " ~ errorMessage(result.error).idup);
        }
        return result.value;
    }
    else static if (is(T == int) || is(T == long) || is(T == uint) || is(T == ulong)) {
        static if (isUnsigned!T)
            auto result = val.tryUint();
        else
            auto result = val.tryInt();
        if (!result.ok)
            throw new ParseException("Expected " ~ T.stringof ~ ": " ~ errorMessage(result.error).idup);
        const n = result.value;
        static if (T.sizeof < n.sizeof) {
            if (n < T.min || n > T.max)
                throw new ParseException("Integer outside " ~ T.stringof ~ " range");
        }
        return cast(T)n;
    }
    else static if (is(T == float) || is(T == double)) {
        auto result = val.tryDouble();
        if (!result.ok)
            throw new ParseException("Expected number: " ~ errorMessage(result.error).idup);
        static if (is(T == float)) {
            if (result.value < -float.max || result.value > float.max)
                throw new ParseException("Number outside float range");
        }
        return cast(T) result.value;
    }
    else static if (isArray!T && !is(T == string) && !is(T == const(char)[])) {
        if (!val.isArray) throw new ParseException("Expected array");
        alias E = typeof(T.init[0]);
        T result;
        // Zero or one element never needs a native cursor or a repeated index scan.
        const count = val.length;
        if (count == 0) return result;
        if (count == 1) return [deserializeValue!E(val[0])];
        foreach (Value element; val) {
            result ~= deserializeValue!E(element);
        }
        return result;
    }
    else {
        static assert(false, "Cannot deserialize type: " ~ T.stringof);
    }
}

private T deserializeStruct(T)(Value val) if (is(T == struct)) {
    if (!val.isObject) throw new ParseException("Expected object");
    T result;
    static foreach (i, field; FieldNameTuple!T) {
        if (val.hasKey(field)) {
            try {
                result.tupleof[i] = deserializeValue!(typeof(result.tupleof[i]))(val[field]);
            } catch (ParseException e) {
                throw new ParseException("Field '" ~ field ~ "': " ~ e.msg);
            }
        }
    }
    return result;
}

// ═══════════════════════════════════════════════════════════════════════════════
// Legacy API Compatibility
// ═══════════════════════════════════════════════════════════════════════════════

/// Serialize struct to JSON (legacy name)
alias toJSON = serialize;

/// Deserialize JSON to struct (legacy name)
alias fromJSON = deserialize;

// ═══════════════════════════════════════════════════════════════════════════════
// Raw JSON Parsing
// ═══════════════════════════════════════════════════════════════════════════════

/**
 * Parse JSON and return the Document that owns the decoded data.
 *
 * WARNING: The returned Document must be kept alive while using Value.
 * String views borrow decoded storage retained by the Document. Read child
 * handles promptly. Copy text if it must outlive the Document.
 *
 * Example:
 * ---
 * auto doc = parseRaw(`{"name":"Alice"}`);
 * if (doc.valid) {
 *     const(char)[] name = doc.root["name"].getString;  // Zero-copy!
 *     string nameCopy = name.idup;  // Copy when needed
 * }
 * ---
 */
Document parseRaw(const(char)[] json) {
    return getParser().parse(json);
}

/// Check if JSON string is valid
bool isValidJSON(const(char)[] json) {
    auto doc = getParser().parse(json);
    return doc.valid;
}

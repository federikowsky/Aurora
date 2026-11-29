/**
 * Schema Validation Middleware
 *
 * Package: aurora.web.middleware.validation
 *
 * Features:
 * - Request body validation using Schema system
 * - Returns 400 on validation error
 * - Supports JSON
 * - Custom error messages
 * - Passes mapped values to an optional callback
 */
module aurora.web.middleware.validation;

import aurora.web.middleware.chain : NextFunction, Middleware;
import aurora.web.context;
import std.json : JSONValue, JSONType, parseJSON, JSONException;

/**
 * ValidationMiddleware - Schema-based request validation
 */
class ValidationMiddleware(Schema)
{
    string errorMessage = "Validation failed";
    
    // Callback to receive validated data (since storage can't hold structs)
    void delegate(Schema) onValidated;
    
    /**
     * Handle request (middleware interface)
     */
    void handle(Context ctx, scope NextFunction next)
    {
        if (ctx.request is null)
        {
            sendValidationError(ctx, "Request is null");
            return;
        }
        auto body = ctx.request.body;
        if (!body.length)
        {
            sendValidationError(ctx, "Request body is empty");
            return;
        }

        Schema validated;
        try
        {
            auto json = parseJSON(body);
            readFields(json, validated);
        }
        catch (JSONException e)
        {
            sendValidationError(ctx, "Invalid JSON: " ~ e.msg);
            return;
        }
        catch (ValidationException e)
        {
            sendValidationError(ctx, e.msg);
            return;
        }
        catch (Exception e)
        {
            sendValidationError(ctx, errorMessage ~ ": " ~ e.msg);
            return;
        }

        if (onValidated !is null) onValidated(validated);
        next();
    }

    private void sendValidationError(ref Context ctx, string message)
    {
        if (ctx.response is null) return;
        static struct InputError { string error; int status; }
        ctx.response.setStatus(400);
        ctx.json(InputError(message, 400));
    }
}

/**
 * ValidationException - Thrown when validation fails
 */
class ValidationException : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__)
    {
        super(msg, file, line);
    }
}

/**
 * Validate JSON against schema
 */
Schema validateJSON(Schema)(ref const JSONValue json)
{
    Schema result;
    readFields(json, result);
    return result;
}

private void readFields(Schema)(ref const JSONValue json, ref Schema result)
{
    import std.traits : Fields, FieldNameTuple;
    import std.conv : to;

    // Validate object type
    if (json.type != JSONType.object)
    {
        throw new ValidationException("Expected object, got " ~ json.type.to!string);
    }
    
    // Validate each field
    static foreach (i, Field; Fields!Schema)
    {
        {
            enum fieldName = FieldNameTuple!Schema[i];
            
            // Check if field exists in JSON
            if (fieldName !in json.object)
            {
                // Check if field has default value
                static if (__traits(compiles, Schema.init.tupleof[i]))
                {
                    // Use default value
                    result.tupleof[i] = Schema.init.tupleof[i];
                }
                else
                {
                    throw new ValidationException("Missing required field: " ~ fieldName);
                }
            }
            else
            {
                // Extract and validate field value
                auto jsonField = json.object[fieldName];
                
                static if (is(Field == string))
                {
                    if (jsonField.type != JSONType.string)
                    {
                        throw new ValidationException("Field '" ~ fieldName ~ "' must be string");
                    }
                    result.tupleof[i] = jsonField.str;
                }
                else static if (is(Field == int) || is(Field == long))
                {
                    if (jsonField.type != JSONType.integer)
                    {
                        throw new ValidationException("Field '" ~ fieldName ~ "' must be integer");
                    }
                    result.tupleof[i] = cast(Field)jsonField.integer;
                }
                else static if (is(Field == bool))
                {
                    if (jsonField.type == JSONType.true_)
                    {
                        result.tupleof[i] = true;
                    }
                    else if (jsonField.type == JSONType.false_)
                    {
                        result.tupleof[i] = false;
                    }
                    else
                    {
                        throw new ValidationException("Field '" ~ fieldName ~ "' must be boolean");
                    }
                }
                else static if (is(Field == struct))
                {
                    // Nested struct
                    result.tupleof[i] = validateJSON!Field(jsonField);
                }
                else static if (is(Field == string[]))
                {
                    // Array of strings
                    if (jsonField.type != JSONType.array)
                    {
                        throw new ValidationException("Field '" ~ fieldName ~ "' must be array");
                    }
                    string[] arr;
                    foreach (elem; jsonField.array)
                    {
                        if (elem.type != JSONType.string)
                        {
                            throw new ValidationException("Array elements must be strings");
                        }
                        arr ~= elem.str;
                    }
                    result.tupleof[i] = arr;
                }
                else
                {
                    // Unsupported type
                    throw new ValidationException("Unsupported field type: " ~ Field.stringof);
                }
            }
        }
    }
}

/**
 * Helper function to create validation middleware
 */
Middleware validateRequest(Schema)()
{
    auto validator = new ValidationMiddleware!Schema();
    
    return (ref Context ctx, scope NextFunction next) {
        validator.handle(ctx, next);
    };
}

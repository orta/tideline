import AjvModule from "ajv";
import observationSchema from "../schemas/observation.json" with { type: "json" };
import manifestSchema from "../schemas/manifest.json" with { type: "json" };
import tideOpsSchema from "../schemas/tide-ops.json" with { type: "json" };

export { manifestSchema, observationSchema, tideOpsSchema };

// ajv is CommonJS; under Deno's interop its class is on .default.
const ajv = new AjvModule.default({ allErrors: true, strict: false });
ajv.addSchema(tideOpsSchema);

export const validateObservation = ajv.compile(observationSchema);
export const validateManifest = ajv.compile(manifestSchema);
export const validateTideOps = ajv.compile(tideOpsSchema);
/** One op on its own, so a single bad op doesn't sink the whole tide. */
export const validateOp = ajv.compile({ $ref: `${tideOpsSchema.$id}#/definitions/op` });

export function describeErrors(
  errors: { instancePath: string; message?: string }[] | null | undefined,
): string {
  return (errors ?? []).map((e) => `${e.instancePath || "/"} ${e.message ?? "invalid"}`).join(
    "; ",
  );
}

import { createRemoteJWKSet, jwtVerify } from "npm:jose@6.1.3";
import { serviceClient } from "../_shared/runtime.ts";
import { handleRunner } from "../_shared/runner.ts";

const issuer="https://token.actions.githubusercontent.com";
const keys=createRemoteJWKSet(new URL(issuer+"/.well-known/jwks"),{timeoutDuration:5000});
const secret=(name:string)=>Deno.env.get(name)??"";
Deno.serve(async(req:Request)=>{
  try {
    const sb=serviceClient();
    return await handleRunner(req,{
      enabled:secret("ARBITER_CLAIMS_ENABLED")==="true",
      policy:JSON.parse(secret("ARBITER_POLICY")),
      root:secret("ARBITER_MAC_ROOT"),webhook:secret("ARBITER_WEBHOOK_SECRET"),
      async verify(jwt) {
        return (await jwtVerify(jwt,keys,{issuer,audience:"codehackademy-arbiter",
          algorithms:["RS256"],maxTokenAge:300,requiredClaims:["sub","exp","iat","jti","nbf"]})).payload;
      },
      async rpc(name,args) {
        const {data,error}=await sb.rpc(name,args);
        if(error) {
          const status=({TS403:403,TS404:404,TS409:409} as Record<string,number>)[error.code]??503;
          throw Response.json({error:{code:status===503?"UNAVAILABLE":"RUN_DECLINED",
            message:"Runner transition declined.",details:{}}},{status,headers:{"cache-control":"no-store"}});
        }
        return data;
      }
    });
  } catch {return new Response(null,{status:503});}
});

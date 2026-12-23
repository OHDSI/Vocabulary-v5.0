/**************************************************************************
* Copyright 2016 Observational Health Data Sciences and Informatics (OHDSI)
*
* Licensed under the Apache License, Version 2.0 (the "License");
* you may not use this file except in compliance with the License.
* You may obtain a copy of the License at
*
* http://www.apache.org/licenses/LICENSE-2.0
*
* Unless required by applicable law or agreed to in writing, software
* distributed under the License is distributed on an "AS IS" BASIS,
* WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
* See the License for the specific language governing permissions and
* limitations under the License.
*
* Author: Denys Kaduk
* Date: 2025, 2026
**************************************************************************/
-- Requires plpython3u, Python requests and the corresponding installation privileges.
-- Supply the API token securely at runtime.
CREATE EXTENSION IF NOT EXISTS plpython3u;

CREATE OR REPLACE FUNCTION sources.ocl_urlencode(p_value text)
RETURNS text
LANGUAGE plpgsql IMMUTABLE STRICT
AS $function$
DECLARE
  v_bytes bytea := convert_to(p_value, 'UTF8');
  v_result text := '';
  v_byte integer;
  i integer;
BEGIN
  FOR i IN 0..octet_length(v_bytes)-1 LOOP
    v_byte := get_byte(v_bytes, i);
    IF v_byte BETWEEN 48 AND 57 OR v_byte BETWEEN 65 AND 90
       OR v_byte BETWEEN 97 AND 122 OR v_byte IN (45, 46, 95, 126) THEN
      v_result := v_result || chr(v_byte);
    ELSE
      v_result := v_result || '%' || upper(lpad(to_hex(v_byte), 2, '0'));
    END IF;
  END LOOP;
  RETURN v_result;
END $function$;

CREATE OR REPLACE FUNCTION sources.py_http_get(
  url text,
  cookies text DEFAULT NULL::text,
  allow_redirects boolean DEFAULT false,
  OUT http_headers json,
  OUT http_content text
)
RETURNS record
LANGUAGE plpython3u VOLATILE PARALLEL UNSAFE
AS $python$
import json
import time
import requests
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from urllib.parse import urljoin, urlsplit

def checked_url(value):
    parts = urlsplit(value)
    if (parts.scheme != 'https' or parts.hostname != 'api.openconceptlab.org'
            or parts.port not in (None, 443) or parts.username or parts.password):
        plpy.error('Only HTTPS requests to api.openconceptlab.org are allowed')
    return value

checked_url(url)
setting = plpy.execute("SELECT current_setting('ocl.token', true) AS token", 1)
token = setting[0]['token'] if setting else None
if not token or not token.strip():
    plpy.error('OCL API token is required: use load_ciel_all(p_token := ...) or SET LOCAL ocl.token')
headers = {'Accept': 'application/json', 'User-Agent': 'OHDSI-CIEL-loader/2026-10-28',
           'Authorization': 'Token ' + token.strip()}
cookie_values = json.loads(cookies) if cookies else None
attempts = 5

with requests.Session() as session:
    for attempt in range(attempts):
        retry_delay = min(2 ** attempt, 30)
        try:
            target = url
            for redirect_count in range(4):
                response = session.get(checked_url(target), headers=headers, cookies=cookie_values,
                                       timeout=(15, 90), allow_redirects=False, verify=True)
                if 300 <= response.status_code < 400:
                    if not allow_redirects or redirect_count == 3:
                        response.close()
                        plpy.error('Unexpected OCL HTTP redirect; use the canonical URL with a trailing slash')
                    target = checked_url(urljoin(target, response.headers.get('Location', '')))
                    response.close()
                    continue
                break

            if 200 <= response.status_code < 300:
                result = (json.dumps(dict(response.headers)), response.text)
                response.close()
                return result

            status = response.status_code
            retry_after = response.headers.get('Retry-After')
            response.close()
            if status not in (429, 500, 502, 503, 504):
                plpy.error('OCL HTTP %s for %s; check the token, account access and URL' % (status, url))
            if retry_after:
                try:
                    retry_delay = max(0.0, float(retry_after))
                except ValueError:
                    try:
                        until = parsedate_to_datetime(retry_after)
                        if until.tzinfo is None:
                            until = until.replace(tzinfo=timezone.utc)
                        retry_delay = max(0.0, (until - datetime.now(timezone.utc)).total_seconds())
                    except (ValueError, TypeError, OverflowError):
                        pass
                if retry_delay > 300:
                    plpy.error('OCL asks to retry after more than 300 seconds; retry the load later')
            if attempt == attempts - 1:
                plpy.error('OCL HTTP %s after %s attempts for %s' % (status, attempts, url))
        except (requests.exceptions.ConnectionError, requests.exceptions.Timeout) as error:
            if attempt == attempts - 1:
                plpy.error('OCL request failed after %s attempts (%s) for %s'
                           % (attempts, type(error).__name__, url))
        time.sleep(retry_delay)
$python$;

CREATE OR REPLACE FUNCTION sources.http_json(url text)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE PARALLEL UNSAFE
AS $function$
DECLARE
  v_body text;
BEGIN
  SELECT h.http_content INTO STRICT v_body
  FROM sources.py_http_get(url, NULL, false) AS h;
  BEGIN
    RETURN v_body::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'OCL returned invalid JSON for %', url;
  END;
END $function$;

-- Validate pagination totals, JSON responses and pagination hosts.
CREATE OR REPLACE FUNCTION sources.ocl_get_page(
  p_url text,
  p_received bigint DEFAULT 0,
  p_expected bigint DEFAULT NULL
)
RETURNS TABLE(items jsonb, next_url text, total_count bigint)
LANGUAGE plpgsql VOLATILE PARALLEL UNSAFE
AS $function$
DECLARE
  v_headers json;
  v_headers_lower jsonb;
  v_body text;
  v_length bigint;
  v_received bigint;
BEGIN
  SELECT h.http_headers, h.http_content INTO STRICT v_headers, v_body
  FROM sources.py_http_get(p_url, NULL, false) AS h;
  BEGIN
    items := v_body::jsonb;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'OCL returned invalid JSON for %', p_url;
  END;
  IF jsonb_typeof(items) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Expected an OCL JSON array for %, received %', p_url, jsonb_typeof(items);
  END IF;

  SELECT COALESCE(jsonb_object_agg(lower(e.key), e.value), '{}'::jsonb)
    INTO v_headers_lower FROM json_each_text(v_headers) AS e;
  IF COALESCE(v_headers_lower->>'num_found', '') !~ '^[0-9]+$' THEN
    RAISE EXCEPTION 'OCL response lacks a valid num_found header: %', p_url;
  END IF;
  total_count := (v_headers_lower->>'num_found')::bigint;
  IF p_expected IS NOT NULL AND total_count <> p_expected THEN
    RAISE EXCEPTION 'OCL result count changed during loading (% -> %); retry a fixed source version',
      p_expected, total_count;
  END IF;
  v_length := jsonb_array_length(items);
  v_received := p_received + v_length;
  IF v_received > total_count THEN
    RAISE EXCEPTION 'OCL returned more records (%) than num_found (%)', v_received, total_count;
  END IF;

  next_url := NULLIF(btrim(v_headers_lower->>'next'), '');
  IF next_url IS NOT NULL THEN
    IF left(next_url, 1) = '/' AND left(next_url, 2) <> '//' THEN
      next_url := 'https://api.openconceptlab.org' || next_url;
    ELSIF left(next_url, 1) = '?' THEN
      next_url := split_part(p_url, '?', 1) || next_url;
    END IF;
    IF left(next_url, 31) <> 'https://api.openconceptlab.org/'
       OR split_part(next_url, '?', 1) <> split_part(p_url, '?', 1)
       OR next_url = p_url THEN
      RAISE EXCEPTION 'Invalid OCL pagination URL for %', p_url;
    END IF;
    IF v_length = 0 OR v_received >= total_count THEN
      RAISE EXCEPTION 'OCL next header contradicts num_found for %', p_url;
    END IF;
  ELSIF v_received <> total_count THEN
    RAISE EXCEPTION 'Incomplete OCL result: % of % records; next header is missing for %',
      v_received, total_count, p_url;
  END IF;
  RETURN NEXT;
END $function$;

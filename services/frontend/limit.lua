-- Each accepted request reserves one of ten atomic slots for 60 seconds.
-- safe_add fails closed on memory pressure instead of evicting active slots.
if os.getenv("WAF_PROFILE") ~= "strict" or ngx.is_subrequest then return end
local slots = ngx.shared.requests
for i=1,10 do
    local ok, err = slots:safe_add(ngx.var.remote_addr .. ":" .. i, 1, 60)
    if ok then return end
    if err ~= "exists" then return ngx.exit(503) end
end
ngx.header["Retry-After"] = 60
ngx.log(ngx.WARN, "WAF rate limit 10/min")
return ngx.exit(429)

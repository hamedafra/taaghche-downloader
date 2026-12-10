--[[--
What `PluginLoader` shows under **Menu → Plugins**.

No `name` field: the loader takes it from the directory name and warns when a
`_meta.lua` supplies one (`pluginloader.lua`, "name in _meta.lua, is deprecated
and will be ignored").  `fullname` is what the list prints.
]]

return {
    fullname = "طاقچه",
    description = "جستجو، انتخاب و دریافت کتاب از طاقچه",
    version = "0.2.3",
}
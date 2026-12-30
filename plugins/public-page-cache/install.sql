-- Registers and enables the Public Page Cache plugin for the whole install.
-- Safe to run again. Flush OJS's cache afterwards (docs/public-page-cache.md).
-- To turn it off: the same UPDATE of plugin_settings with '0', then the flush.
INSERT INTO plugin_settings (plugin_name, context_id, setting_name, setting_value, setting_type)
  SELECT 'publicpagecacheplugin', NULL, 'enabled', '1', 'bool' FROM DUAL
  WHERE NOT EXISTS (SELECT 1 FROM plugin_settings
                    WHERE plugin_name = 'publicpagecacheplugin' AND context_id IS NULL AND setting_name = 'enabled');
UPDATE plugin_settings SET setting_value = '1'
  WHERE plugin_name = 'publicpagecacheplugin' AND context_id IS NULL AND setting_name = 'enabled';
INSERT INTO versions (major, minor, revision, build, date_installed, current, product_type, product, product_class_name, lazy_load, sitewide)
  SELECT 1, 0, 0, 0, NOW(), 1, 'plugins.generic', 'publicPageCache', 'PublicPageCachePlugin', 1, 1 FROM DUAL
  WHERE NOT EXISTS (SELECT 1 FROM versions WHERE product_type = 'plugins.generic' AND product = 'publicPageCache');

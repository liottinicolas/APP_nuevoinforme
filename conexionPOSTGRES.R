library(DBI)
library(RPostgres)
library(sf)

# =============================================================================
## CONEXIÓN A POSTGRESQL ----
# =============================================================================

#' Abre una conexión a la base de datos PostgreSQL/QGIS de la IMM.
#'
#' Usá dbDisconnect(con) cuando termines de trabajar para liberar la conexión.
#'
#' @param host     Host del servidor.
#' @param port     Puerto.
#' @param dbname   Nombre de la base de datos.
#' @param user     Usuario.
#' @param password Contraseña. Por defecto se lee de la variable de entorno
#'                 POSTGRES_PASSWORD (definida en .Renviron, que no se versiona).
#' @return Objeto de conexión DBI.
conectar_postgres <- function(
  host     = "pdbqgistest.imm.gub.uy",
  port     = 5411,
  dbname   = "qgis",
  user     = "qgis",
  password = Sys.getenv("POSTGRES_PASSWORD")
) {
  if (!nzchar(password)) {
    stop("Falta la contraseña de PostgreSQL: agregá POSTGRES_PASSWORD=... ",
         "a tu .Renviron (usethis::edit_r_environ()) y reiniciá R.")
  }
  con <- DBI::dbConnect(
    RPostgres::Postgres(),
    dbname   = dbname,
    host     = host,
    port     = port,
    user     = user,
    password = password
  )
  cat("Conectado a:", dbname, "en", host, "\n")
  con
}

#' Lista todas las tablas disponibles en la base de datos.
#'
#' @param con Conexión DBI activa.
#' @return Data frame con columnas table_schema y table_name.
listar_tablas_postgres <- function(con) {
  DBI::dbGetQuery(con, "
    SELECT table_schema, table_name
    FROM information_schema.tables
    WHERE table_type = 'BASE TABLE'
      AND table_schema NOT IN ('information_schema', 'pg_catalog')
    ORDER BY table_schema, table_name;
  ")
}

# =============================================================================
## LLAMADA ----
# =============================================================================

con <- conectar_postgres()

# Opcional: ver qué tablas hay disponibles
tablas <- listar_tablas_postgres(con)
print(tablas)

# Al terminar de trabajar, cerrar la conexión:
 dbDisconnect(con)

# =============================================================================
## LEER CAPAS ----
# =============================================================================

#' Carga una capa espacial (o tabla) desde PostgreSQL.
#'
#' @param con     Conexión DBI activa (salida de conectar_postgres()).
#' @param tabla   Nombre de la tabla en la base de datos.
#' @param schema  Esquema donde está la tabla (por defecto "public").
#' @return Objeto sf con la capa cargada.
leer_capa_postgres <- function(con, tabla, schema = "public") {
  cat("Leyendo:", schema, "::", tabla, "...\n")
  tryCatch(
    sf::st_read(con, DBI::Id(schema = schema, table = tabla), quiet = TRUE),
    error = function(e) {
      message("Error al leer '", tabla, "': ", e$message)
      NULL
    }
  )
}

#' Descarga una capa desde PostgreSQL y la guarda en disco (RDS + GPKG).
#'
#' Estructura generada:
#'   <base_dir>/RDS/<tabla>.rds
#'   <base_dir>/GPKG/<tabla>.gpkg
#'
#' @param con      Conexión DBI activa.
#' @param tabla    Nombre de la tabla.
#' @param schema   Esquema (por defecto "public").
#' @param base_dir Carpeta raíz de almacenamiento.
#' @return El objeto sf descargado (invisible).
actualizar_capa_postgres <- function(con, tabla, schema = "public", base_dir = "db/POSTGRES") {

  # 1. Leer desde la base
  sf_obj <- leer_capa_postgres(con, tabla, schema)
  if (is.null(sf_obj)) {
    message("No se pudo actualizar '", tabla, "': la capa no se descargó.")
    return(invisible(NULL))
  }

  # Nombre de archivo seguro (reemplaza espacios y caracteres especiales)
  nombre_archivo <- gsub("[^a-zA-Z0-9_]", "_", tabla)

  # 2. Guardar RDS
  dir_rds <- file.path(base_dir, "RDS")
  dir.create(dir_rds, recursive = TRUE, showWarnings = FALSE)
  ruta_rds <- file.path(dir_rds, paste0(nombre_archivo, ".rds"))
  saveRDS(sf_obj, ruta_rds)
  cat("  RDS  guardado:", ruta_rds, "\n")

  # 3. Guardar GPKG (un archivo por capa; se reemplaza si ya existe)
  dir_gpkg  <- file.path(base_dir, "GPKG")
  dir.create(dir_gpkg, recursive = TRUE, showWarnings = FALSE)
  gpkg_path <- file.path(dir_gpkg, paste0(nombre_archivo, ".gpkg"))

  sf::st_write(sf_obj, dsn = gpkg_path, layer = nombre_archivo,
               driver = "GPKG", delete_dsn = TRUE, quiet = TRUE)
  cat("  GPKG guardado:", gpkg_path, "(capa:", nombre_archivo, ")\n")

  invisible(sf_obj)
}

# ---------------------------------------------------------------

#' Carga una capa desde disco (sin necesitar conexión a la base de datos).
#'
#' @param tabla    Nombre de la tabla (el mismo que se usó en actualizar_capa_postgres).
#' @param base_dir Carpeta raíz de almacenamiento.
#' @param formato  "RDS" o "GPKG".
#' @return Objeto sf.
cargar_capa_local_postgres <- function(tabla, base_dir = "db/POSTGRES", formato = c("RDS", "GPKG")) {
  formato        <- match.arg(formato)
  nombre_archivo <- gsub("[^a-zA-Z0-9_]", "_", tabla)

  if (formato == "RDS") {
    ruta <- file.path(base_dir, "RDS", paste0(nombre_archivo, ".rds"))
    if (!file.exists(ruta)) stop("No existe el archivo: ", ruta)
    cat("Cargando desde RDS:", ruta, "\n")
    readRDS(ruta)

  } else {
    gpkg_path <- file.path(base_dir, "GPKG", paste0(nombre_archivo, ".gpkg"))
    # Compatibilidad: capas guardadas antes en el GPKG único
    if (!file.exists(gpkg_path)) gpkg_path <- file.path(base_dir, "GPKG", "capas.gpkg")
    if (!file.exists(gpkg_path)) stop("No existe el archivo: ", gpkg_path)
    cat("Cargando desde GPKG:", gpkg_path, "(capa:", nombre_archivo, ")\n")
    sf::st_read(gpkg_path, layer = nombre_archivo, quiet = TRUE)
  }
}

#' Carga todas las capas de barrido, papeleo y avenidas (online u offline).
#'
#' Si se pasa una conexión activa `con`, busca y descarga las capas directamente de la base de datos.
#' Si `con` es NULL o inválida, intenta cargarlas desde los archivos locales (RDS o GPKG).
#'
#' @param con      Conexión DBI activa (opcional).
#' @param base_dir Carpeta raíz de almacenamiento local (por defecto "db/POSTGRES").
#' @param formato  Formato de carga local ("RDS" o "GPKG").
#' @return Una lista nombrada de objetos sf.
cargar_capas_barrido <- function(con = NULL, base_dir = "db/POSTGRES", formato = c("RDS", "GPKG")) {
  formato <- match.arg(formato)
  patron  <- "barrido|papeleo|avenida"

  if (!is.null(con) && DBI::dbIsValid(con)) {
    cat("Cargando capas de barrido desde la base de datos PostgreSQL...\n")
    tablas <- listar_tablas_postgres(con)
    
    # Filtrar capas de barrido en el esquema public usando base R
    idx <- (tablas$table_schema == "public") & grepl(patron, tablas$table_name, ignore.case = TRUE)
    capas_filtradas <- tablas$table_name[idx]

    if (length(capas_filtradas) == 0) {
      warning("No se encontraron capas que coincidan con '", patron, "' en la base de datos.")
      return(list())
    }

    capas <- list()
    for (capa in capas_filtradas) {
      sf_obj <- leer_capa_postgres(con, capa, schema = "public")
      if (!is.null(sf_obj)) {
        capas[[capa]] <- sf_obj
      }
    }
    return(capas)
  } else {
    cat("Cargando capas de barrido desde almacenamiento local (", formato, ")...\n", sep = "")
    if (formato == "RDS") {
      dir_rds <- file.path(base_dir, "RDS")
      if (!dir.exists(dir_rds)) {
        stop("No existe el directorio de RDS: ", dir_rds)
      }
      archivos <- list.files(dir_rds, pattern = "\\.rds$", full.names = FALSE)
      archivos_filtrados <- archivos[grepl(patron, archivos, ignore.case = TRUE)]

      if (length(archivos_filtrados) == 0) {
        warning("No se encontraron archivos RDS de barrido/papeleo/avenida.")
        return(list())
      }

      capas <- list()
      for (arch in archivos_filtrados) {
        nombre_capa <- sub("\\.rds$", "", arch)
        ruta <- file.path(dir_rds, arch)
        capas[[nombre_capa]] <- readRDS(ruta)
      }
      return(capas)
    } else {
      dir_gpkg <- file.path(base_dir, "GPKG")
      if (!dir.exists(dir_gpkg)) {
        stop("No existe el directorio de GPKG: ", dir_gpkg)
      }
      archivos <- list.files(dir_gpkg, pattern = "\\.gpkg$", full.names = FALSE)
      archivos <- archivos[archivos != "capas.gpkg"]
      archivos_filtrados <- archivos[grepl(patron, archivos, ignore.case = TRUE)]

      if (length(archivos_filtrados) > 0) {
        capas <- list()
        for (arch in archivos_filtrados) {
          nombre_capa <- sub("\\.gpkg$", "", arch)
          capas[[nombre_capa]] <- sf::st_read(file.path(dir_gpkg, arch), quiet = TRUE)
        }
        return(capas)
      }

      # Compatibilidad: capas guardadas antes en el GPKG único
      gpkg_path <- file.path(dir_gpkg, "capas.gpkg")
      if (!file.exists(gpkg_path)) {
        warning("No se encontraron archivos GPKG de barrido/papeleo/avenida.")
        return(list())
      }
      capas_existentes <- tryCatch(sf::st_layers(gpkg_path)$name, error = function(e) character(0))
      capas_filtradas  <- capas_existentes[grepl(patron, capas_existentes, ignore.case = TRUE)]

      if (length(capas_filtradas) == 0) {
        warning("No se encontraron capas de barrido/papeleo/avenida en el GPKG.")
        return(list())
      }

      capas <- list()
      for (capa in capas_filtradas) {
        capas[[capa]] <- sf::st_read(gpkg_path, layer = capa, quiet = TRUE)
      }
      return(capas)
    }
  }
}



# =============================================================================
## PRUEBA / EJEMPLOS DE USO ----
# =============================================================================

# --- PASO 1: actualizar desde la base (requiere conexión) ---
# con <- conectar_postgres()
# capa_intra <- actualizar_capa_postgres(con, "Intradomiciliario_operativo")
# PLUMA_movimientos <- actualizar_capa_postgres(con, "PLUMA_movimientos")
# papeleras <- actualizar_capa_postgres(con, "papeleras")
# circuitos <- actualizar_capa_postgres(con,"Circuitos con turnos y frecuencias")
# # #circuitos_intra <- leer_capa_postgres(con,"Circuitos_intradomiciliaria")
# # PLUMA_movimientos <- leer_capa_postgres(con,"PLUMA_movimientos")
# # #recoleccionManual_aPie <- leer_capa_postgres(con,"RECOLECCION MANUAL A PIE")
# # recoleccionManual_Puntos <- leer_capa_postgres(con,"RECOLECCION MANUAL PUNTOS")
# # recoleccionManual_rutas <- leer_capa_postgres(con,"RECOLECCION MANUAL RUTAS")
# # recoleccionManual_zonas <- leer_capa_postgres(con,"RECOLECCION MANUAL ZONAS")
# Hogares_sustentables_union <- leer_capa_postgres(con,"Hogares_sustentables_union")
# 
# 
# dbDisconnect(con)

# --- PASO 2: la próxima vez, cargar desde disco (sin conexión) ---
Hogares_sustentables_union <- actualizar_capa_postgres(con,"Hogares_sustentables_union")
recoleccion_manual_zonas <- actualizar_capa_postgres(con,"RECOLECCION MANUAL ZONAS")
recoleccion_manual_rutas <- actualizar_capa_postgres(con,"RECOLECCION MANUAL RUTAS")


# --- Verificar que cargó bien ---
# nrow(capa_intra)
# names(capa_intra)
# plot(sf::st_geometry(capa_intra))

# =============================================================================

# PAPELERAS

library(leaflet)
library(sf)
library(dplyr)

# 1. PREPARACIÓN DE DATOS (Limpieza y asegurar proyección WGS84)
papeleras_web <- papeleras %>%
  st_transform(4326) %>%
  st_cast("POINT") %>%
  mutate(municipio = as.factor(municipio)) # Convertir a factor para los colores


# ==============================================================================
# COSA 1: RESUMEN ESTADÍSTICO (Se mostrará en tu Consola de R)
# ==============================================================================
cat("\n===============================================\n")
cat("   RESUMEN DE PAPELERAS POR MUNICIPIO\n")
cat("===============================================\n")

resumen_municipios <- papeleras_web %>%
  st_drop_geometry() %>%       # Quitamos la geometría para que calcule rápido
  group_by(municipio) %>%      # Agrupamos por la columna municipio
  summarise(
    ubicaciones_totales = n(),                              # Cuenta cuántos puntos hay
    papeleras_fisicas = sum(cantidad, na.rm = TRUE)        # Suma la columna 'cantidad' (si tiene datos)
  ) %>% 
  arrange(desc(ubicaciones_totales)) # Ordena de mayor a menor

# Imprime la tabla en la consola
print(resumen_municipios)
cat("===============================================\n\n")


# ==============================================================================
# COSA 2: MAPA INTERACTIVO AGRUPADO (Se mostrará en la pestaña 'Viewer')
# ==============================================================================

# Crear una paleta de colores automática basada en tus municipios
paleta_colores <- colorFactor(palette = "Set1", domain = papeleras_web$municipio)

# Inicializar el mapa base con el servicio WMS de la Intendencia de Montevideo
mapa_completo <- leaflet() %>%
  addWMSTiles(
    baseUrl = "https://montevideo.gub.uy/app/geowebcache/service/wms",
    layers = "mapstore-base:capas_base",
    options = WMSTileOptions(format = "image/png", transparent = TRUE),
    attribution = "Cartografía Básica - IM"
  )

# Extraer la lista de municipios únicos presentes en tus datos
lista_municipios <- unique(papeleras_web$municipio)

# Bucle (Loop) para agregar de forma automática cada municipio como una capa independiente
for (mun in lista_municipios) {
  # Filtramos los puntos correspondientes únicamente al municipio actual de la vuelta
  datos_filtrados <- papeleras_web %>% filter(municipio == mun)
  
  mapa_completo <- mapa_completo %>%
    addCircleMarkers(
      data = datos_filtrados,
      color = paleta_colores(mun),     # Color del borde del punto
      fillColor = paleta_colores(mun), # Color del relleno
      fillOpacity = 0.7,
      radius = 4.5,                    # Tamaño de los puntos
      label = ~paste("Mun:", municipio, "- Calle:", calle, "esq.", esquina),
      group = as.character(mun)        # <--- AQUÍ creamos el grupo para el control
    )
}

# Configurar controles de capas, agregar la leyenda y centrar la vista
mapa_completo <- mapa_completo %>%
  addLayersControl(
    overlayGroups = as.character(lista_municipios),
    options = layersControlOptions(collapsed = FALSE) # Mantiene el menú abierto para fácil selección
  ) %>%
  addLegend(
    pal = paleta_colores,
    values = papeleras_web$municipio,
    title = "Municipios",
    position = "bottomright"
  ) %>%
  setView(lng = -56.16, lat = -34.85, zoom = 11)

# Mostrar el mapa final en RStudio
mapa_completo

#########################





























# capa_Circuitos_intradomiciliaria <- st_read(con, Id(schema = "public", table = "Circuitos_intradomiciliaria"))
# capa_circuitos_con_turnos_y_frecuencias <- st_read(con, Id(schema = "public", table = "Circuitos con turnos y frecuencias"))
# capa_v_mdg_accesos <- st_read(con, Id(schema = "public", table = "v_mdg_accesos"))
# capa_pos_ferias <- st_read(con, Id(schema = "public", table = "pos_ferias"))
# capa_imm_municipios <- st_read(con, Id(schema = "public", table = "imm_municipios"))
# capa_DEPARTAMENTO <- st_read(con, Id(schema = "public", table = "DEPARTAMENTO"))
# capa_ESPACIOS_LIBRES <- st_read(con, Id(schema = "public", table = "ESPACIOS LIBRES"))
# 
# capa_Intradomiciliario_operativo <- st_read(con, Id(schema = "public", table = "ESPACIOS LIBRES"))


# 
# 15       public                                      FIDEICOMISO_POSICIONES_MR
# 16       public                                            FIDEICOMISO_RUTA_MR
# 17       public                                            FIDEICOMISO_ZONA_MR
# 
# 19       public                                    INTRADOMICILIARIO_PROPUESTA
# 20       public                                                  Intra_proximo
# 21       public                                    Intradomiciliario_operativo
# 
# 26       public                          Obras Viales (Afectaciones laterales)
# 27       public                                                   Obras viales
# 28       public                                  Obras viales (cambio de ruta)
# 
# 32       public                                              PLUMA_movimientos
# 
# 44       public                             Puntos operativos de Div. Limpieza
# 45       public                                                  RBB_Operativo
# 46       public                                              RBB_beneficiarios
# 47       public                                                     RBB_puntos
# 
# 50       public                                       RECOLECCION MANUAL A PIE
# 51       public                                      RECOLECCION MANUAL PUNTOS
# 52       public                                       RECOLECCION MANUAL RUTAS
# 53       public                                       RECOLECCION MANUAL ZONAS
# 
# 65       public                                                        barrios
# 67       public                                   ide:ide_v_sig_comunales_ubic
# 68       public                                  ide:ide_v_sig_municipios_ubic
# 71       public                          imm:mobile_v_mdg_vias_multilinestring







# 2. Leemos la capa específica
# 'public' es el esquema y 'Intradomiciliario_operativo' es la tabla
capa_intra <- st_read(con, Id(schema = "public", table = "Intradomiciliario_operativo"))
capa_intra_proximo <- st_read(con, Id(schema = "public", table = "Intra_proximo"))


########################## CREO LAS MATRICULAS CON SUS CAMIONES Y CSOO
  
# Crear el data frame con la información de la flota
# 1. Definición de los bloques de datos según el orden de la imagen
bloque_1 <- data.frame(
  Matricula = c(1862, 3008, 1891, 1900, 3014, 2619, 3114, 3116, 3117, 3119),
  Marca     = c(rep("Freightliner", 6), rep("Scania 280", 4)),
  Servicio  = "Mezclado",
  stringsAsFactors = FALSE
)

bloque_2 <- data.frame(
  Matricula = c(1858, 2196, 2198, 2199, 2202, 2203, 2640, 2980, 3156, 3157, 3159, 3160, 3161, 3162),
  Marca     = c(rep("Freightliner", 8), rep("Scania 280", 6)),
  Servicio  = "Mezclado",
  stringsAsFactors = FALSE
)

bloque_3 <- data.frame(
  Matricula = c(1863, 1869, 1897, 1898, 1899, 1902, 2192, 2462, 2668, 2685, 2689, 2846, 2907, 2924, 
                1889, 2183, 2186, 2187, 2190, 2370, 2464, 2733, 2979, 3127),
  Marca     = c(rep("Freightliner", 23), "Scania"),
  Servicio  = "Mezclado",
  stringsAsFactors = FALSE
)

bloque_4 <- data.frame(
  Matricula = c(2184, 2185, 2188, 2200, 2201, 2204, 2205, 2463, 3115, 3128, 3129, 3155),
  Marca     = c(rep("Freightliner", 8), rep("Scania 280", 4)),
  Servicio  = "Reciclable",
  stringsAsFactors = FALSE
)

# 2. Combinar los bloques en un único Data Frame
df_flota <- rbind(bloque_1, bloque_2, bloque_3, bloque_4)

# 3. Agregar el prefijo "SIM" a la columna Matricula
df_flota$Matricula <- paste0("SIM", df_flota$Matricula)

rm(bloque_1,bloque_2,bloque_3,bloque_4)

########################



## PRUEBA MAPAS
#st_write(capa_intra, "vistas/mapas/capa_intra_montevideo.geojson", driver = "GeoJSON", delete_dsn = TRUE)
capa_filtrada_CAPURRO_2 <- capa_intra[capa_intra$nombre == "CAPURRO 2", ] # Ejemplo de filtro

capa_filtrada_CARRASCO_2 <- capa_intra[capa_intra$nombre == "CARRASCO 2", ] # Ejemplo de filtro


# --- 1. PREPARAR CAPA TERRITORIAL FILTRADA ---
temp_path_intra <- tempfile(fileext = ".geojson")
st_write(capa_filtrada_CARRASCO_2, temp_path_intra, driver = "GeoJSON")

# Capa json del recorrido del camion
capa_recorrido <- st_read("vistas/mapas/SIM_reciclable.json")

# --- 2. CALCULAR PUNTOS SUPERPUESTOS (INTERSECCIÓN) ---
# Aseguramos misma proyección
capa_recorrido <- st_transform(capa_recorrido, st_crs(capa_filtrada_CARRASCO_2))
# Intersección: Solo los puntos que cayeron dentro de Capurro
puntos_solapados <- st_intersection(capa_recorrido, capa_filtrada_CARRASCO_2)

# Extraemos el valor de referencia
matricula_ref <- puntos_solapados$matricula[1]

# Buscamos el servicio
servicio_encontrado <- df_flota %>% 
  filter(Matricula == matricula_ref) %>% 
  pull(Servicio)

# Asignamos (si el resultado tiene datos)
if(length(servicio_encontrado) > 0) {
  puntos_solapados <- puntos_solapados %>% 
    mutate(FRACCION = servicio_encontrado[1])
}

temp_path_puntos <- tempfile(fileext = ".geojson")
st_write(puntos_solapados, temp_path_puntos, driver = "GeoJSON")





# --- 3. LLAMAR A PYTHON CON DOS ARGUMENTOS ---
# El primer argumento será sys.argv[1] y el segundo sys.argv[2]
system2(python_venv, args = c("vistas/mapas/mapa_intra.py", 
                              temp_path_intra, 
                              temp_path_puntos))

system2(python_venv, args = c("vistas/mapas/mapa_intra_estatico.py", 
                              temp_path_intra, 
                              temp_path_puntos))


# system2(python_venv, args = "vistas/mapas/mapa_intra_hormiga.py")









##### MAPA BASE IM ----

# Instalación si no los tenés
# install.packages("leaflet")

library(leaflet)

# La URL base para el servicio WMS de GeoWebCache suele ser esta:
wms_url <- "https://montevideo.gub.uy/app/geowebcache/service/wms"

leaflet() %>%
  addTiles() %>% # Capa base de OpenStreetMap (opcional, para referencia)
  addWMSTiles(
    baseUrl = wms_url,
    layers = "mapstore-base:capas_base",
    options = WMSTileOptions(
      format = "image/png",
      transparent = TRUE,
      version = "1.1.1" # Versión estándar compatible
    ),
    attribution = "Cartografía Básica - Intendencia de Montevideo"
  ) %>%
  # Centramos el mapa en Montevideo
  setView(lng = -56.16, lat = -34.90, zoom = 12)


#### mapa prueba con base im y municipois ----


library(leaflet)
library(sf)

# 1. Preparar la capa de municipios (Asegurar WGS84)
municipios_web <- st_transform(capa_imm_municipios, 4326)


# 2. Crear el mapa con ambas capas
mapa_completo <- leaflet() %>%
  # --- CAPA 1: El fondo (WMS de la IM) ---
  addWMSTiles(
    baseUrl = "https://montevideo.gub.uy/app/geowebcache/service/wms",
    layers = "mapstore-base:capas_base",
    options = WMSTileOptions(
      format = "image/png", 
      transparent = TRUE
    ),
    attribution = "Cartografía Básica - IM",
    group = "Mapa Base (WMS)"
  ) %>%
  
  # --- CAPA 2: Los polígonos (Tus datos de municipios) ---
  addPolygons(
    data = municipios_web,
    color = "blue",          # Color de la línea del borde
    weight = 2,              # Grosor de la línea
    fillColor = "royalblue", # Color del relleno
    fillOpacity = 0.2,       # Opacidad baja para ver las calles debajo
    label = ~muninom,        # Etiqueta al pasar el mouse
    group = "Municipios"
  ) %>%
  
  addPolygons(
    data = capa_intra,
    color = "red",          # Borde rojo
    weight = 1,
    fillColor = "orange",   # Relleno naranja
    fillOpacity = 0.3,
    label = ~nombre, # Cambia esto por el nombre de la columna en tus datos
    group = "nombre"       # Nombre del grupo para el control
  ) %>%
  
  # --- EXTRAS: Controles ---
  addLayersControl(
    overlayGroups = c("Mapa Base (WMS)", "Municipios"),
    options = layersControlOptions(collapsed = FALSE)
  ) %>%
  setView(lng = -56.16, lat = -34.85, zoom = 11)

# Mostrar el mapa
mapa_completo

library(htmlwidgets)
saveWidget(mapa_completo, "Mapa_Total_Montevidex.html", selfcontained = TRUE)


#### mapa base + contenedores historico ----
library(leaflet)
library(leaflet.extras)
library(sf)
library(htmlwidgets)

# 1. Transformación de capas
municipios_web <- st_transform(capa_imm_municipios, 4326)
historico_web  <- st_transform(HISTORICO_posiciones_de_baja, 4326)

# 2. Construcción del Mapa
mapa_final <- leaflet() %>%
  addWMSTiles(
    baseUrl = "https://montevideo.gub.uy/app/geowebcache/service/wms",
    layers = "mapstore-base:capas_base",
    options = WMSTileOptions(format = "image/png", transparent = TRUE),
    group = "Mapa Base (IM)"
  ) %>%
  
  addPolygons(
    data = municipios_web,
    color = "#444444", weight = 1, fillColor = "blue", fillOpacity = 0.1,
    label = ~paste0("Municipio ", muninom),
    group = "Municipios"
  ) %>%
  
  addCircleMarkers(
    data = historico_web,
    radius = 5, color = "red", stroke = FALSE, fillOpacity = 0.7,
    group = "Puntos de Baja",
    label = ~as.character(GID),
    popup = ~paste0("<b>GID:</b> ", GID, "<br><b>Recorrido:</b> ", COD_RECORRIDO)
  ) %>%
  
  # --- AQUÍ ESTÁ EL CAMBIO IMPORTANTE ---
  # Usamos searchOptions() para pasarle el placeholder correctamente
  addSearchOSM(
    options = searchOptions(
      textPlaceholder = "Buscar dirección (ej: 18 de Julio y Ejido)",
      zoom = 16,
      collapsed = FALSE # Para que el buscador aparezca ya abierto
    )
  ) %>%
  
  # Buscador de tus datos (GID)
  addSearchFeatures(
    targetGroups = "Puntos de Baja",
    options = searchFeaturesOptions(
      zoom = 18, 
      openPopup = TRUE,
      textPlaceholder = "Buscar por GID..."
    )
  ) %>%
  
  addLayersControl(
    overlayGroups = c("Municipios", "Puntos de Baja"),
    options = layersControlOptions(collapsed = FALSE)
  ) %>%
  setView(lng = -56.16, lat = -34.85, zoom = 12)

# 3. Guardar el archivo
saveWidget(mapa_final, file = "Reporte_Geografico_IM.html", selfcontained = TRUE)

# Mostrar el mapa
mapa_final
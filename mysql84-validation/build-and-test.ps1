$ErrorActionPreference='Stop'
function Run($cmd,[string[]]$a) {
  Write-Host ">>> $cmd $a"
  & $cmd @a
  if($LASTEXITCODE -ne 0){throw "Failed ($LASTEXITCODE): $cmd $a"}
}
$cfg=$env:CFG
$root=(Get-Location).Path.Replace('\','/')
if($cfg -notin @('Release','Debug')){throw 'Invalid CFG'}
New-Item -ItemType Directory -Force src,archives,out | Out-Null
if($IsWindows){
  $vs=& "C:\Program Files (x86)\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
  if(!$vs){throw 'VS2022 not found'}
  Import-Module "$vs\Common7\Tools\Microsoft.VisualStudio.DevShell.dll"
  Enter-VsDevShell -VsInstallPath $vs -SkipAutomaticLocation -DevCmdArguments '-arch=x64 -host_arch=x64'
  Run choco @('install','winflexbison3','-y','--no-progress')
  if(!(Get-Command nasm -ErrorAction SilentlyContinue)){Run choco @('install','nasm','-y','--no-progress')}
  if(!(Get-Command perl -ErrorAction SilentlyContinue)){Run choco @('install','strawberryperl','-y','--no-progress')}
  $env:PATH="C:\ProgramData\chocolatey\bin;C:\Strawberry\perl\bin;C:\Program Files\NASM;"+$env:PATH
}else{
  Run sudo @('apt-get','update')
  Run sudo @('apt-get','install','-y','build-essential','bison','pkg-config','libncurses-dev','libtirpc-dev','libaio-dev','perl')
}
Run python @('-m','pip','install','cmake==3.28.6')
$cmake=(& python -c "import cmake, os; print(os.path.join(cmake.CMAKE_BIN_DIR,'cmake.exe' if os.name=='nt' else 'cmake'))").Trim()
Run $cmake @('--version')
function Fetch($file,$urls){
  foreach($u in $urls){
    & curl -fL --retry 2 --connect-timeout 30 -o $file $u
    if($LASTEXITCODE -eq 0){return}
  }
  throw "Download failed: $file"
}
Fetch archives/openssl.tar.gz @('https://github.com/openssl/openssl/releases/download/openssl-3.5.8/openssl-3.5.8.tar.gz')
Fetch archives/mysql.tar.gz @('https://cdn.mysql.com/archives/mysql-8.4/mysql-8.4.0.tar.gz','https://github.com/mysql/mysql-server/archive/refs/tags/mysql-8.4.0.tar.gz')
Fetch archives/connector.tar.gz @('https://cdn.mysql.com/archives/c-cpp/mysql-connector-c++-8.4.0-src.tar.gz','https://github.com/mysql/mysql-connector-cpp/archive/refs/tags/8.4.0.tar.gz')
Fetch archives/boost.tar.gz @('https://archives.boost.io/release/1.83.0/source/boost_1_83_0.tar.gz')
Get-ChildItem archives/*.tar.gz|Get-FileHash -Algorithm SHA256|Format-Table -AutoSize|Out-String|Tee-Object -FilePath out/source-sha256.txt
foreach($n in @('openssl','mysql','connector','boost')){
  New-Item -ItemType Directory -Force "src/$n"|Out-Null
  Run tar @('-xf',"archives/$n.tar.gz",'-C',"src/$n",'--strip-components=1')
}
$version=Get-Content src/openssl/VERSION.dat -Raw
if($version -notmatch '(?m)^MAJOR=3$' -or $version -notmatch '(?m)^MINOR=5$' -or $version -notmatch '(?m)^PATCH=8$'){throw "OpenSSL version mismatch: $version"}
if(!(Select-String -Path src/boost/boost/version.hpp -Pattern '^#define BOOST_VERSION 108300$')){throw 'Boost version mismatch'}
$prefix="$root/out/ssl"
$mode=if($cfg -eq 'Debug'){'--debug'}else{'--release'}
Push-Location src/openssl
try{
  if($IsWindows){
    Run perl @('Configure','VC-WIN64A','shared',$mode,"--prefix=$prefix","--openssldir=$prefix/ssl")
    Run nmake @()
    Run nmake @('install_sw')
  }else{
    Run ./Configure @('linux-x86_64','shared','-fPIC',$mode,"--prefix=$prefix","--openssldir=$prefix/ssl",'--libdir=lib')
    Run make @('-j','4')
    Run make @('install_sw')
  }
}finally{Pop-Location}
if($IsWindows){
  $ssl=Get-ChildItem out/ssl -Recurse -File -Filter libssl_static.lib|Select-Object -First 1
  $crypto=Get-ChildItem out/ssl -Recurse -File -Filter libcrypto_static.lib|Select-Object -First 1
  if(!$ssl -or !$crypto){throw 'OpenSSL static libraries missing'}
  foreach($name in @('libssl.lib','libcrypto.lib','libssl-3-x64.dll','libcrypto-3-x64.dll')){
    if(!(Get-ChildItem out/ssl -Recurse -File -Filter $name)){throw "OpenSSL shared output missing: $name"}
  }
  $sslStatic=$ssl.FullName.Replace('\','/')
  $cryptoStatic=$crypto.FullName.Replace('\','/')
  $env:PATH="$prefix/bin;"+$env:PATH
  Run "$prefix/bin/openssl.exe" @('version','-a')
}else{
  foreach($name in @('libssl.a','libcrypto.a','libssl.so.3','libcrypto.so.3')){
    if(!(Test-Path "$prefix/lib/$name")){throw "OpenSSL output missing: $name"}
  }
  $sslStatic="$prefix/lib/libssl.a"
  $cryptoStatic="$prefix/lib/libcrypto.a"
  $env:LD_LIBRARY_PATH="$prefix/lib"
  Run "$prefix/bin/openssl" @('version','-a')
}
# Test OpenSSL in both modes using the same installed public headers.
@'
#include <openssl/ssl.h>
#include <openssl/crypto.h>
#include <stdio.h>
int main(void) {
    SSL_CTX *ctx = SSL_CTX_new(TLS_method());
    if (!ctx) return 1;
    printf("%s\n", OpenSSL_version(OPENSSL_VERSION));
    SSL_CTX_free(ctx);
    return OpenSSL_version_num() == OPENSSL_VERSION_NUMBER ? 0 : 2;
}
'@|Set-Content out/openssl-probe.c
if($IsWindows){
  $crt=if($cfg -eq 'Debug'){'/MDd'}else{'/MD'}
  Run cl.exe @('/nologo',$crt,"/I$prefix/include","/Fo$root/out/ssl-static.obj","/Fe$root/out/ssl-static.exe",'out/openssl-probe.c',$sslStatic,$cryptoStatic,'ws2_32.lib','crypt32.lib','advapi32.lib','user32.lib','bcrypt.lib')
  $impSsl=(Get-ChildItem out/ssl -Recurse -File -Filter libssl.lib|Select-Object -First 1).FullName
  $impCrypto=(Get-ChildItem out/ssl -Recurse -File -Filter libcrypto.lib|Select-Object -First 1).FullName
  Run cl.exe @('/nologo',$crt,"/I$prefix/include","/Fo$root/out/ssl-shared.obj","/Fe$root/out/ssl-shared.exe",'out/openssl-probe.c',$impSsl,$impCrypto)
  Run "$root/out/ssl-static.exe" @()
  Run "$root/out/ssl-shared.exe" @()
  $sd=& dumpbin /DEPENDENTS out/ssl-static.exe
  $dd=& dumpbin /DEPENDENTS out/ssl-shared.exe
}else{
  Run cc @("-I$prefix/include",'out/openssl-probe.c',$sslStatic,$cryptoStatic,'-ldl','-pthread','-o','out/ssl-static')
  Run cc @("-I$prefix/include",'out/openssl-probe.c',"-L$prefix/lib",'-lssl','-lcrypto','-o','out/ssl-shared')
  Run ./out/ssl-static @()
  Run ./out/ssl-shared @()
  $sd=& ldd out/ssl-static
  $dd=& ldd out/ssl-shared
}
$sd|Set-Content out/openssl-static-dependencies.txt
$dd|Set-Content out/openssl-shared-dependencies.txt
if($sd|Select-String '(?i)libssl|libcrypto'){throw 'OpenSSL static probe uses shared libs'}
if(!($dd|Select-String '(?i)libssl') -or !($dd|Select-String '(?i)libcrypto')){throw 'OpenSSL shared probe lacks shared libs'}
Write-Host 'OPENSSL_STATIC_AND_SHARED_PASS'
# Build only MySQL's client archive and its prerequisites.
$dbg=if($cfg -eq 'Debug'){'ON'}else{'OFF'}
$opts=@('-S','src/mysql','-B','out/mysql-build',"-DCMAKE_BUILD_TYPE=$cfg","-DWITH_DEBUG=$dbg",'-DWITHOUT_SERVER=ON','-DWITH_ROUTER=OFF','-DWITH_UNIT_TESTS=OFF','-DWITH_AUTHENTICATION_CLIENT_PLUGINS=OFF','-DWITH_AUTHENTICATION_WEBAUTHN=OFF','-DWITH_FIDO=none','-DWITH_ZLIB=bundled','-DWITH_ZSTD=bundled','-DMYSQL_MAINTAINER_MODE=OFF',"-DWITH_SSL=$prefix","-DOPENSSL_LIBRARY=$sslStatic","-DCRYPTO_LIBRARY=$cryptoStatic",'-DCMAKE_POSITION_INDEPENDENT_CODE=ON')
if($IsWindows){
  $opts+=@('-G','Visual Studio 17 2022','-A','x64',"-DCMAKE_CONFIGURATION_TYPES=$cfg","-DCMAKE_TRY_COMPILE_CONFIGURATION=$cfg",'-DLINK_STATIC_RUNTIME_LIBRARIES=OFF')
  $b=Get-Command win_bison -ErrorAction SilentlyContinue
  if($b){$opts+="-DBISON_EXECUTABLE=$($b.Source)"}
}
Run $cmake $opts
Run $cmake @('--build','out/mysql-build','--config',$cfg,'--target','mysqlclient','--parallel','4')
$name=if($IsWindows){'mysqlclient.lib'}else{'libmysqlclient.a'}
$lib=Get-ChildItem out/mysql-build -Recurse -File -Filter $name|Where-Object FullName -Match 'archive_output_directory'|Select-Object -First 1
if(!$lib){$lib=Get-ChildItem out/mysql-build -Recurse -File -Filter $name|Select-Object -First 1}
if(!$lib){throw 'mysqlclient archive missing'}
New-Item -ItemType Directory -Force out/mysql/include,out/mysql/lib,out/mysql/lib/debug|Out-Null
Copy-Item src/mysql/include/* out/mysql/include -Recurse -Force
Copy-Item out/mysql-build/include/* out/mysql/include -Recurse -Force
Copy-Item $lib.FullName "out/mysql/lib/$name"
if($cfg -eq 'Debug'){Copy-Item $lib.FullName "out/mysql/lib/debug/$name"}
# Connector uses Boost headers only.
$opts=@('-S','src/connector','-B','out/connector-build',"-DCMAKE_BUILD_TYPE=$cfg",'-DBUILD_STATIC=ON','-DWITH_JDBC=ON','-DMYSQLCLIENT_STATIC_LINKING=ON','-DMYSQLCLIENT_STATIC_BINDING=ON','-DWITH_TESTS=OFF','-DWITH_DOC=OFF','-DBUNDLE_DEPENDENCIES=OFF',"-DMYSQL_INCLUDE_DIR=$root/out/mysql/include","-DMYSQL_LIB_DIR=$root/out/mysql/lib","-DWITH_BOOST=$root/src/boost","-DWITH_SSL=$prefix",'-DOPENSSL_USE_STATIC_LIBS=ON',"-DOPENSSL_INCLUDE_DIR=$prefix/include","-DCMAKE_INSTALL_PREFIX=$root/out/connector",'-DCMAKE_POSITION_INDEPENDENT_CODE=ON')
if($IsWindows){
  $opts+=@('-G','Visual Studio 17 2022','-A','x64',"-DCMAKE_CONFIGURATION_TYPES=$cfg","-DCMAKE_TRY_COMPILE_CONFIGURATION=$cfg",'-DSTATIC_MSVCRT=OFF',"-DSSL_EAY_RELEASE=$sslStatic","-DLIB_EAY_RELEASE=$cryptoStatic","-DSSL_EAY_DEBUG=$sslStatic","-DLIB_EAY_DEBUG=$cryptoStatic")
  if($cfg -eq 'Debug'){$opts+="-DMYSQL_LIB_DEBUG=$root/out/mysql/lib/debug/mysqlclient.lib"}
}else{
  $opts+=@("-DOPENSSL_SSL_LIBRARY=$sslStatic","-DOPENSSL_CRYPTO_LIBRARY=$cryptoStatic")
}
Run $cmake $opts
Run $cmake @('--build','out/connector-build','--config',$cfg,'--parallel','4')
Run $cmake @('--install','out/connector-build','--config',$cfg)
# Assemble standalone JDBC SDK.
$name=if($IsWindows){'mysqlcppconn-static.lib'}else{'libmysqlcppconn-static.a'}
$jdbc=Get-ChildItem out/connector -Recurse -File -Filter $name|Select-Object -First 1
if(!$jdbc){throw 'JDBC archive missing'}
New-Item -ItemType Directory -Force out/sdk/include,out/sdk/lib,probe|Out-Null
Copy-Item out/connector/include/jdbc/* out/sdk/include -Recurse -Force
$dest="$root/out/sdk/lib/$name"
if($IsWindows){
  $symbols=& dumpbin /LINKERMEMBER:1 $jdbc.FullName
  if($LASTEXITCODE){throw 'dumpbin failed'}
  if(!($symbols|Select-String '\bmysql_real_connect$')){throw 'MySQL Client not merged'}
  $a=@('/NOLOGO',"/OUT:$dest",$jdbc.FullName)
  if(!($symbols|Select-String '\bSSL_CTX_new$')){$a+=$sslStatic}
  if(!($symbols|Select-String '\bEVP_DigestInit_ex$')){$a+=$cryptoStatic}
  Run lib.exe $a
}else{
  $symbols=& nm -g --defined-only $jdbc.FullName 2>$null
  if(!($symbols|Select-String '\bmysql_real_connect$')){throw 'MySQL Client not merged'}
  $mri=@("CREATE $dest","ADDLIB $($jdbc.FullName)")
  if(!($symbols|Select-String '\bSSL_CTX_new$')){$mri+="ADDLIB $sslStatic"}
  if(!($symbols|Select-String '\bEVP_DigestInit_ex$')){$mri+="ADDLIB $cryptoStatic"}
  $mri+=@('SAVE','END')
  ($mri -join [char]10)|& ar -M
  if($LASTEXITCODE){throw 'ar merge failed'}
  Run ranlib @($dest)
}
@'
cmake_minimum_required(VERSION 3.16)
project(probe LANGUAGES CXX)
add_executable(probe main.cpp)
target_compile_features(probe PRIVATE cxx_std_17)
target_compile_definitions(probe PRIVATE STATIC_CONCPP)
target_include_directories(probe PRIVATE "${SDK}/include")
if(MSVC)
  set_property(TARGET probe PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>DLL")
  target_link_libraries(probe PRIVATE "${SDK}/lib/mysqlcppconn-static.lib" ws2_32 crypt32 dnsapi advapi32 user32 gdi32 secur32 bcrypt iphlpapi)
else()
  find_package(Threads REQUIRED)
  target_link_libraries(probe PRIVATE "${SDK}/lib/libmysqlcppconn-static.a" Threads::Threads ${CMAKE_DL_LIBS} resolv m)
endif()
'@|Set-Content probe/CMakeLists.txt
@'
#include <mysql_driver.h>
#include <mysql_connection.h>
#include <cppconn/statement.h>
#include <cppconn/prepared_statement.h>
#include <cppconn/resultset.h>
#include <cstdlib>
#include <iostream>
int main() {
  auto* d=sql::mysql::get_mysql_driver_instance();
  if(!d) return 1;
  const char* url=std::getenv("MYSQL_TEST_URL");
  if(!url){std::cout<<"DRIVER_INIT_OK\n";return 0;}
  const char* pw=std::getenv("MYSQL_TEST_PASSWORD");
  auto* c=d->connect(url,"root",pw?pw:"");
  auto* s=c->createStatement();
  auto* r=s->executeQuery("SELECT 1");
  if(!r->next()||r->getInt(1)!=1)return 2;
  delete r;
  auto* p=c->prepareStatement("SELECT ?+1");
  p->setInt(1,41);
  r=p->executeQuery();
  if(!r->next()||r->getInt(1)!=42)return 3;
  delete r;delete p;
  c->setAutoCommit(false);c->commit();c->rollback();c->setAutoCommit(true);
  r=s->executeQuery("SHOW SESSION STATUS LIKE 'Ssl_cipher'");
  if(!r->next()||r->getString(2).length()==0)return 4;
  std::cout<<"TLS_CIPHER="<<r->getString(2).c_str()<<"\nDATABASE_TEST_OK\n";
  delete r;delete s;delete c;
  return 0;
}
'@|Set-Content probe/main.cpp
$opts=@('-S','probe','-B','out/probe',"-DSDK=$root/out/sdk","-DCMAKE_BUILD_TYPE=$cfg")
if($IsWindows){$opts+=@('-G','Visual Studio 17 2022','-A','x64')}
Run $cmake $opts
Run $cmake @('--build','out/probe','--config',$cfg)
if($IsWindows){
  $exe="$root/out/probe/$cfg/probe.exe"
  $deps=& dumpbin /DEPENDENTS $exe
}else{
  $exe="$root/out/probe/probe"
  $deps=& ldd $exe
}
$deps|Tee-Object -FilePath out/final-dependencies.txt
if($deps|Select-String '(?i)libmysql|mysqlcppconn|libssl|libcrypto'){throw 'Unexpected MySQL/OpenSSL shared dependency'}
Run $exe @()
$env:MYSQL_TEST_URL='tcp://127.0.0.1:3307'
if($IsWindows){
  Fetch server.zip @('https://cdn.mysql.com/archives/mysql-8.4/mysql-8.4.0-winx64.zip')
  Run tar @('-xf','server.zip')
  $server=(Resolve-Path mysql-8.4.0-winx64).Path
  $data="$server/data-ci"
  $mysqld="$server/bin/mysqld.exe"
  Run $mysqld @('--no-defaults','--initialize-insecure',"--basedir=$server","--datadir=$data",'--console')
  $proc=Start-Process $mysqld -ArgumentList @('--no-defaults',"--basedir=$server","--datadir=$data",'--port=3307','--bind-address=127.0.0.1','--mysqlx=OFF','--console') -PassThru -RedirectStandardOutput out/server.stdout -RedirectStandardError out/server.stderr
  $env:MYSQL_TEST_PASSWORD=''
  try{
    $ready=$false
    for($i=0;$i -lt 60;$i++){
      & "$server/bin/mysqladmin.exe" -h127.0.0.1 -P3307 -uroot ping 2>$null
      if($LASTEXITCODE -eq 0){$ready=$true;break}
      Start-Sleep -Seconds 2
    }
    if(!$ready){throw 'Server not ready'}
    Run $exe @()
  }finally{if(!$proc.HasExited){Stop-Process -Id $proc.Id -Force}}
}else{
  $env:MYSQL_TEST_PASSWORD='local-ci-only'
  Run docker @('run','-d','--name','mysql84-ci','-e','MYSQL_ROOT_PASSWORD=local-ci-only','-e','MYSQL_ROOT_HOST=%','-p','127.0.0.1:3307:3306','mysql:8.4.0')
  try{
    $ready=$false
    for($i=0;$i -lt 90;$i++){
      docker exec mysql84-ci mysqladmin -uroot -plocal-ci-only ping 2>$null
      if($LASTEXITCODE -eq 0){$ready=$true;break}
      Start-Sleep -Seconds 2
    }
    if(!$ready){throw 'Server not ready'}
    Run $exe @()
  }finally{docker logs mysql84-ci;docker rm -f mysql84-ci}
}
'PASS: both OpenSSL modes; static MySQL/Connector SDK; SQL and TLS'|Set-Content out/PASS.txt
